#define WIN32_LEAN_AND_MEAN
#define NOMINMAX
#include <Windows.h>
#include <AudioEngineBaseAPO.h>
#include <audiomediatype.h>
#include <ks.h>
#include <ksmedia.h>
#include <strsafe.h>

#include "DSPWindowsAPO.h"

#include <algorithm>
#include <array>
#include <atomic>
#include <cmath>
#include <cstdint>
#include <filesystem>
#include <fstream>
#include <iterator>
#include <limits>
#include <new>
#include <string>
#include <system_error>
#include <thread>
#include <vector>

namespace {

const CLSID CLSID_DSPMonitorAPO = {
    0x4e8d9f72, 0x3985, 0x4f5c, {0xa8, 0x11, 0x5d, 0x2d, 0x4b, 0x93, 0x70, 0x61}};
constexpr UINT32 kMaximumFramesPerBlock = 16384;

const APO_REG_PROPERTIES g_apoProperties = {
    CLSID_DSPMonitorAPO,
    static_cast<APO_FLAG>(APO_FLAG_DEFAULT | APO_FLAG_INPLACE),
    L"DSPMonitor Endpoint Effect",
    L"Copyright (c) 2026 Yue Wang",
    1,
    0,
    1,
    1,
    1,
    1,
    std::numeric_limits<UINT32>::max(),
    1,
    {__uuidof(IAudioSystemEffects)}};

std::atomic<ULONG> g_liveObjects{0};
std::atomic<ULONG> g_serverLocks{0};
HMODULE g_module = nullptr;

using ApoCreateFunction = decltype(&dspmonitor_apo_create);
using ApoProcessFunction = decltype(&dspmonitor_apo_process);
using ApoDestroyFunction = decltype(&dspmonitor_apo_destroy);

HRESULT GetConfigurationDirectory(std::filesystem::path& directory) {
    wchar_t programData[MAX_PATH]{};
    const DWORD length =
        GetEnvironmentVariableW(L"ProgramData", programData, static_cast<DWORD>(std::size(programData)));
    if (length == 0) {
        return HRESULT_FROM_WIN32(GetLastError());
    }
    if (length >= std::size(programData)) {
        return HRESULT_FROM_WIN32(ERROR_INSUFFICIENT_BUFFER);
    }

    directory = programData;
    directory /= L"DSPMonitor";
    return S_OK;
}

HRESULT ReadConfiguration(std::string& json) {
    std::filesystem::path path;
    HRESULT result = GetConfigurationDirectory(path);
    if (FAILED(result)) {
        return result;
    }
    path /= L"config.json";
    std::ifstream file(path, std::ios::binary);
    if (!file) {
        return HRESULT_FROM_WIN32(ERROR_FILE_NOT_FOUND);
    }

    json.assign(std::istreambuf_iterator<char>(file), std::istreambuf_iterator<char>());
    return json.empty() ? HRESULT_FROM_WIN32(ERROR_INVALID_DATA) : S_OK;
}

void LogWatcherError(DWORD error) {
    wchar_t message[128]{};
    StringCchPrintfW(
        message, std::size(message),
        L"DSPMonitor APO: config watcher failed (Win32 %lu)\n", error);
    OutputDebugStringW(message);
}

void LogDiagnostic(const wchar_t* message) noexcept {
    HANDLE file = CreateFileW(
        L"C:\\ProgramData\\DSPMonitor\\apo-diagnostics.log",
        FILE_APPEND_DATA, FILE_SHARE_READ | FILE_SHARE_WRITE, nullptr,
        OPEN_ALWAYS, FILE_ATTRIBUTE_NORMAL, nullptr);
    if (file == INVALID_HANDLE_VALUE) {
        return;
    }

    SYSTEMTIME now{};
    GetLocalTime(&now);
    wchar_t line[768]{};
    StringCchPrintfW(
        line, std::size(line),
        L"%04u-%02u-%02u %02u:%02u:%02u.%03u %s\r\n",
        now.wYear, now.wMonth, now.wDay, now.wHour, now.wMinute, now.wSecond,
        now.wMilliseconds, message);
    char utf8[1536]{};
    const int byteCount = WideCharToMultiByte(
        CP_UTF8, 0, line, -1, utf8, static_cast<int>(std::size(utf8)), nullptr, nullptr);
    if (byteCount > 1) {
        DWORD written = 0;
        WriteFile(file, utf8, static_cast<DWORD>(byteCount - 1), &written, nullptr);
    }
    CloseHandle(file);
}

void LogDiagnosticResult(const wchar_t* action, HRESULT result) noexcept {
    wchar_t message[256]{};
    StringCchPrintfW(
        message, std::size(message), L"%s failed (HRESULT 0x%08lX)",
        action, static_cast<unsigned long>(result));
    LogDiagnostic(message);
}

class ActiveCallback final {
public:
    explicit ActiveCallback(std::atomic<UINT32>& activeCallbacks) noexcept
        : activeCallbacks_(activeCallbacks) {
        activeCallbacks_.fetch_add(1, std::memory_order_seq_cst);
    }

    ~ActiveCallback() {
        activeCallbacks_.fetch_sub(1, std::memory_order_seq_cst);
    }

private:
    std::atomic<UINT32>& activeCallbacks_;
};

HRESULT LoadDSPBridge(
    HMODULE& module,
    ApoCreateFunction& create,
    ApoProcessFunction& process,
    ApoDestroyFunction& destroy) {
    std::wstring modulePath(32768, L'\0');
    const DWORD length = GetModuleFileNameW(
        g_module, modulePath.data(), static_cast<DWORD>(modulePath.size()));
    if (length == 0) {
        return HRESULT_FROM_WIN32(GetLastError());
    }
    if (length >= modulePath.size()) {
        return HRESULT_FROM_WIN32(ERROR_INSUFFICIENT_BUFFER);
    }
    modulePath.resize(length);
    const auto bridgePath =
        (std::filesystem::path(modulePath).parent_path() / L"DSPWindowsAPOCore.dll").wstring();
    HMODULE loaded = LoadLibraryExW(
        bridgePath.c_str(), nullptr,
        LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR | LOAD_LIBRARY_SEARCH_DEFAULT_DIRS);
    if (loaded == nullptr) {
        return HRESULT_FROM_WIN32(GetLastError());
    }
    HMODULE pinned = nullptr;
    if (!GetModuleHandleExW(
            GET_MODULE_HANDLE_EX_FLAG_PIN, bridgePath.c_str(), &pinned)) {
        return HRESULT_FROM_WIN32(GetLastError());
    }

    auto bridgeCreate = reinterpret_cast<ApoCreateFunction>(
        GetProcAddress(loaded, "dspmonitor_apo_create"));
    auto bridgeProcess = reinterpret_cast<ApoProcessFunction>(
        GetProcAddress(loaded, "dspmonitor_apo_process"));
    auto bridgeDestroy = reinterpret_cast<ApoDestroyFunction>(
        GetProcAddress(loaded, "dspmonitor_apo_destroy"));
    if (bridgeCreate == nullptr || bridgeProcess == nullptr || bridgeDestroy == nullptr) {
        FreeLibrary(loaded);
        return HRESULT_FROM_WIN32(ERROR_PROC_NOT_FOUND);
    }

    module = loaded;
    create = bridgeCreate;
    process = bridgeProcess;
    destroy = bridgeDestroy;
    return S_OK;
}

HRESULT ReadFormat(IAudioMediaType* mediaType, UNCOMPRESSEDAUDIOFORMAT& format) {
    if (mediaType == nullptr) {
        return APOERR_FORMAT_NOT_SUPPORTED;
    }

    HRESULT result = mediaType->GetUncompressedAudioFormat(&format);
    if (FAILED(result)) {
        return result;
    }
    const bool isFloat32 =
        format.guidFormatType == KSDATAFORMAT_SUBTYPE_IEEE_FLOAT &&
        format.dwBytesPerSampleContainer == sizeof(float) &&
        format.dwValidBitsPerSample == 32;
    const bool isPcm16 =
        format.guidFormatType == KSDATAFORMAT_SUBTYPE_PCM &&
        format.dwBytesPerSampleContainer == sizeof(INT16) &&
        format.dwValidBitsPerSample == 16;
    if ((!isFloat32 && !isPcm16) ||
        format.dwSamplesPerFrame == 0 || format.dwSamplesPerFrame > 64 ||
        format.fFramesPerSecond < AUDIO_MIN_FRAMERATE ||
        format.fFramesPerSecond > AUDIO_MAX_FRAMERATE) {
        return APOERR_FORMAT_NOT_SUPPORTED;
    }
    return S_OK;
}

bool SameFormat(const UNCOMPRESSEDAUDIOFORMAT& left, const UNCOMPRESSEDAUDIOFORMAT& right) {
    return left.dwSamplesPerFrame == right.dwSamplesPerFrame &&
        left.dwBytesPerSampleContainer == right.dwBytesPerSampleContainer &&
        left.dwValidBitsPerSample == right.dwValidBitsPerSample &&
        left.dwChannelMask == right.dwChannelMask &&
        left.fFramesPerSecond == right.fFramesPerSecond &&
        left.guidFormatType == right.guidFormatType;
}

HRESULT CheckRequestedFormat(
    IAudioMediaType* opposite,
    IAudioMediaType* requested,
    IAudioMediaType** supported) {
    if (supported != nullptr) {
        *supported = nullptr;
    }
    if (requested == nullptr) {
        return APOERR_FORMAT_NOT_SUPPORTED;
    }

    UNCOMPRESSEDAUDIOFORMAT requestedFormat{};
    HRESULT result = ReadFormat(requested, requestedFormat);
    if (FAILED(result)) {
        return result;
    }
    if (opposite != nullptr) {
        UNCOMPRESSEDAUDIOFORMAT oppositeFormat{};
        result = ReadFormat(opposite, oppositeFormat);
        if (FAILED(result) || !SameFormat(requestedFormat, oppositeFormat)) {
            return APOERR_FORMAT_NOT_SUPPORTED;
        }
    }
    return S_OK;
}

class DSPMonitorAPO final : public IAudioProcessingObject,
                            public IAudioProcessingObjectRT,
                            public IAudioProcessingObjectConfiguration,
                            public IAudioSystemEffects {
    friend class APOClassFactory;

    class NonDelegatingUnknown final : public IUnknown {
    public:
        explicit NonDelegatingUnknown(DSPMonitorAPO* owner) noexcept : owner_(owner) {}

        HRESULT STDMETHODCALLTYPE QueryInterface(REFIID iid, void** object) override {
            return owner_->NonDelegatingQueryInterface(iid, object);
        }

        ULONG STDMETHODCALLTYPE AddRef() override {
            return owner_->NonDelegatingAddRef();
        }

        ULONG STDMETHODCALLTYPE Release() override {
            return owner_->NonDelegatingRelease();
        }

    private:
        DSPMonitorAPO* owner_;
    };

public:
    explicit DSPMonitorAPO(IUnknown* outerUnknown) noexcept
        : outerUnknown_(outerUnknown), innerUnknown_(this) {
        g_liveObjects.fetch_add(1, std::memory_order_relaxed);
        LogDiagnostic(L"APO object constructed");
    }

    ~DSPMonitorAPO() {
        ReleaseProcessor();
        g_liveObjects.fetch_sub(1, std::memory_order_relaxed);
    }

    HRESULT STDMETHODCALLTYPE QueryInterface(REFIID iid, void** object) override {
        if (object == nullptr) {
            return E_POINTER;
        }
        *object = nullptr;

        if (outerUnknown_ != nullptr) {
            return outerUnknown_->QueryInterface(iid, object);
        }
        return NonDelegatingQueryInterface(iid, object);
    }

    ULONG STDMETHODCALLTYPE AddRef() override {
        return outerUnknown_ != nullptr
            ? outerUnknown_->AddRef()
            : NonDelegatingAddRef();
    }

    ULONG STDMETHODCALLTYPE Release() override {
        return outerUnknown_ != nullptr
            ? outerUnknown_->Release()
            : NonDelegatingRelease();
    }

private:
    HRESULT NonDelegatingQueryInterface(REFIID iid, void** object) {
        LogDiagnostic(L"Inner nondelegating QueryInterface called");
        if (object == nullptr) {
            return E_POINTER;
        }
        *object = nullptr;

        if (iid == __uuidof(IUnknown)) {
            *object = static_cast<IUnknown*>(&innerUnknown_);
            NonDelegatingAddRef();
        } else if (iid == __uuidof(IAudioProcessingObject)) {
            *object = static_cast<IAudioProcessingObject*>(this);
        } else if (iid == __uuidof(IAudioProcessingObjectRT)) {
            *object = static_cast<IAudioProcessingObjectRT*>(this);
        } else if (iid == __uuidof(IAudioProcessingObjectConfiguration)) {
            *object = static_cast<IAudioProcessingObjectConfiguration*>(this);
        } else if (iid == __uuidof(IAudioSystemEffects)) {
            *object = static_cast<IAudioSystemEffects*>(this);
        } else {
            return E_NOINTERFACE;
        }

        if (iid != __uuidof(IUnknown)) {
            AddRef();
        }
        LogDiagnostic(L"Inner nondelegating QueryInterface succeeded");
        return S_OK;
    }

    ULONG NonDelegatingAddRef() {
        return references_.fetch_add(1, std::memory_order_relaxed) + 1;
    }

    ULONG NonDelegatingRelease() {
        const ULONG remaining = references_.fetch_sub(1, std::memory_order_acq_rel) - 1;
        if (remaining == 0) {
            delete this;
        }
        return remaining;
    }

public:
    HRESULT STDMETHODCALLTYPE Reset() override {
        return locked_ ? APOERR_APO_LOCKED : S_OK;
    }

    HRESULT STDMETHODCALLTYPE GetLatency(HNSTIME* latency) override {
        if (latency == nullptr) {
            return E_POINTER;
        }
        *latency = 0;
        return S_OK;
    }

    HRESULT STDMETHODCALLTYPE GetRegistrationProperties(APO_REG_PROPERTIES** properties) override {
        LogDiagnostic(L"GetRegistrationProperties called");
        if (properties == nullptr) {
            return E_POINTER;
        }
        *properties = nullptr;
        auto* copy = static_cast<APO_REG_PROPERTIES*>(CoTaskMemAlloc(sizeof(g_apoProperties)));
        if (copy == nullptr) {
            return E_OUTOFMEMORY;
        }
        *copy = g_apoProperties;
        *properties = copy;
        return S_OK;
    }

    HRESULT STDMETHODCALLTYPE Initialize(UINT32 dataSize, BYTE* data) override {
        LogDiagnostic(L"Initialize entered");
        if (initialized_) {
            return APOERR_ALREADY_INITIALIZED;
        }
        if (data == nullptr && dataSize == 0) {
            initialized_ = true;
            return S_OK;
        }
        if (data == nullptr || dataSize < sizeof(APOInitBaseStruct)) {
            return E_INVALIDARG;
        }
        const auto* init = reinterpret_cast<const APOInitBaseStruct*>(data);
        if (init->clsid != CLSID_DSPMonitorAPO) {
            return APOERR_INVALID_APO_CLSID;
        }
        if (init->cbSize != dataSize) {
            return E_INVALIDARG;
        }
        initialized_ = true;
        LogDiagnostic(L"Initialize succeeded");
        return S_OK;
    }

    HRESULT STDMETHODCALLTYPE IsInputFormatSupported(
        IAudioMediaType* outputFormat,
        IAudioMediaType* requestedInputFormat,
        IAudioMediaType** supportedInputFormat) override {
        const HRESULT result =
            CheckRequestedFormat(outputFormat, requestedInputFormat, supportedInputFormat);
        if (FAILED(result)) {
            LogDiagnosticResult(L"input format negotiation", result);
        }
        return result;
    }

    HRESULT STDMETHODCALLTYPE IsOutputFormatSupported(
        IAudioMediaType* inputFormat,
        IAudioMediaType* requestedOutputFormat,
        IAudioMediaType** supportedOutputFormat) override {
        const HRESULT result =
            CheckRequestedFormat(inputFormat, requestedOutputFormat, supportedOutputFormat);
        if (FAILED(result)) {
            LogDiagnosticResult(L"output format negotiation", result);
        }
        return result;
    }

    HRESULT STDMETHODCALLTYPE GetInputChannelCount(UINT32* channelCount) override {
        if (channelCount == nullptr) {
            return E_POINTER;
        }
        if (!initialized_) {
            return APOERR_NOT_INITIALIZED;
        }
        *channelCount = channels_ == 0 ? 2 : channels_;
        return S_OK;
    }

    UINT32 STDMETHODCALLTYPE CalcInputFrames(UINT32 outputFrames) override {
        return outputFrames;
    }

    UINT32 STDMETHODCALLTYPE CalcOutputFrames(UINT32 inputFrames) override {
        return inputFrames;
    }

    HRESULT STDMETHODCALLTYPE LockForProcess(
        UINT32 inputCount,
        APO_CONNECTION_DESCRIPTOR** inputConnections,
        UINT32 outputCount,
        APO_CONNECTION_DESCRIPTOR** outputConnections) override {
        LogDiagnostic(L"LockForProcess entered");
        if (inputCount != 1 || outputCount != 1 || inputConnections == nullptr ||
            outputConnections == nullptr || inputConnections[0] == nullptr ||
            outputConnections[0] == nullptr) {
            LogDiagnosticResult(L"LockForProcess connections", APOERR_NUM_CONNECTIONS_INVALID);
            return APOERR_NUM_CONNECTIONS_INVALID;
        }
        if (!initialized_) {
            LogDiagnosticResult(L"LockForProcess initialization", APOERR_NOT_INITIALIZED);
            return APOERR_NOT_INITIALIZED;
        }
        if (locked_) {
            LogDiagnosticResult(L"LockForProcess state", APOERR_APO_LOCKED);
            return APOERR_APO_LOCKED;
        }
        const UINT32 maxFrames = outputConnections[0]->u32MaxFrameCount;
        if (maxFrames == 0 || maxFrames > kMaximumFramesPerBlock ||
            inputConnections[0]->pFormat == nullptr ||
            outputConnections[0]->pFormat == nullptr) {
            LogDiagnosticResult(L"LockForProcess frame or format", APOERR_INVALID_CONNECTION_FORMAT);
            return APOERR_INVALID_CONNECTION_FORMAT;
        }

        UNCOMPRESSEDAUDIOFORMAT inputFormat{};
        UNCOMPRESSEDAUDIOFORMAT outputFormat{};
        HRESULT result = ReadFormat(inputConnections[0]->pFormat, inputFormat);
        if (FAILED(result)) {
            LogDiagnosticResult(L"input format parsing", result);
            return result;
        }
        result = ReadFormat(outputConnections[0]->pFormat, outputFormat);
        if (FAILED(result)) {
            LogDiagnosticResult(L"output format parsing", result);
            return APOERR_INVALID_CONNECTION_FORMAT;
        }
        if (!SameFormat(inputFormat, outputFormat)) {
            LogDiagnosticResult(
                L"input/output format pair validation", APOERR_INVALID_CONNECTION_FORMAT);
            return APOERR_INVALID_CONNECTION_FORMAT;
        }

        const UINT32 channels = inputFormat.dwSamplesPerFrame;
        const UINT32 bytesPerSample = inputFormat.dwBytesPerSampleContainer;
        if (static_cast<size_t>(maxFrames) > SIZE_MAX / channels / bytesPerSample ||
            maxFrames > static_cast<UINT32>(INT32_MAX)) {
            LogDiagnosticResult(L"LockForProcess dimensions", E_INVALIDARG);
            return E_INVALIDARG;
        }

        const size_t sampleCount = static_cast<size_t>(maxFrames) * channels;
        const bool isPcm16 = inputFormat.guidFormatType == KSDATAFORMAT_SUBTYPE_PCM;
        try {
            silence_.assign(sampleCount, 0.0f);
            if (isPcm16) {
                conversionInput_.assign(sampleCount, 0.0f);
                conversionOutput_.assign(sampleCount, 0.0f);
            } else {
                conversionInput_.clear();
                conversionOutput_.clear();
            }
        } catch (const std::bad_alloc&) {
            LogDiagnosticResult(L"LockForProcess buffer allocation", E_OUTOFMEMORY);
            return E_OUTOFMEMORY;
        }

        const auto sampleRate = static_cast<INT32>(inputFormat.fFramesPerSecond + 0.5f);
        try {
            result = LoadDSPBridge(bridgeModule_, create_, process_, destroy_);
        } catch (const std::bad_alloc&) {
            LogDiagnosticResult(L"DSP bridge loading", E_OUTOFMEMORY);
            return E_OUTOFMEMORY;
        } catch (const std::filesystem::filesystem_error&) {
            LogDiagnosticResult(L"DSP bridge path", HRESULT_FROM_WIN32(ERROR_PATH_NOT_FOUND));
            return HRESULT_FROM_WIN32(ERROR_PATH_NOT_FOUND);
        }
        if (FAILED(result)) {
            LogDiagnosticResult(L"DSP bridge loading", result);
            return result;
        }

        std::string json;
        try {
            result = ReadConfiguration(json);
        } catch (const std::bad_alloc&) {
            ReleaseProcessor();
            return E_OUTOFMEMORY;
        } catch (const std::filesystem::filesystem_error&) {
            ReleaseProcessor();
            return HRESULT_FROM_WIN32(ERROR_PATH_NOT_FOUND);
        }
        if (FAILED(result)) {
            LogDiagnosticResult(L"config read", result);
            OutputDebugStringW(L"DSPMonitor APO: unable to read ProgramData\\DSPMonitor\\config.json\n");
            ReleaseProcessor();
            return result;
        }

        void* processor = nullptr;
        result = CreateDSPProcessor(
            json, sampleRate, channels, maxFrames, &processor);
        if (FAILED(result)) {
            LogDiagnosticResult(L"initial pipeline creation", result);
            ReleaseProcessor();
            return result;
        }

        activeConfigJSON_.swap(json);
        processor_.store(processor, std::memory_order_seq_cst);
        maxFrames_ = maxFrames;
        channels_ = channels;
        sampleRate_ = sampleRate;
        isPcm16_ = isPcm16;
        result = StartConfigWatcher();
        if (FAILED(result)) {
            LogDiagnosticResult(L"config watcher startup", result);
            ReleaseProcessor();
            maxFrames_ = 0;
            channels_ = 0;
            sampleRate_ = 0;
            isPcm16_ = false;
            return result;
        }
        locked_ = true;
        LogDiagnostic(L"LockForProcess succeeded");
        return S_OK;
    }

    HRESULT STDMETHODCALLTYPE UnlockForProcess() override {
        if (!locked_) {
            return APOERR_ALREADY_UNLOCKED;
        }
        ReleaseProcessor();
        maxFrames_ = 0;
        channels_ = 0;
        sampleRate_ = 0;
        silence_.clear();
        conversionInput_.clear();
        conversionOutput_.clear();
        isPcm16_ = false;
        locked_ = false;
        return S_OK;
    }

    void STDMETHODCALLTYPE APOProcess(
        UINT32 inputCount,
        APO_CONNECTION_PROPERTY** inputConnections,
        UINT32 outputCount,
        APO_CONNECTION_PROPERTY** outputConnections) override {
        processCalls_.fetch_add(1, std::memory_order_relaxed);
        if (outputCount != 1 || outputConnections == nullptr || outputConnections[0] == nullptr) {
            return;
        }

        APO_CONNECTION_PROPERTY* output = outputConnections[0];
        output->u32ValidFrameCount = 0;
        output->u32BufferFlags = BUFFER_SILENT;
        ActiveCallback callback(activeCallbacks_);
        void* processor = processor_.load(std::memory_order_seq_cst);
        if (inputCount != 1 || inputConnections == nullptr || inputConnections[0] == nullptr ||
            processor == nullptr || output->pBuffer == 0) {
            lastProcessStatus_.store(DSPMonitorAPOStatusInvalidArgument, std::memory_order_relaxed);
            return;
        }

        const APO_CONNECTION_PROPERTY* input = inputConnections[0];
        const UINT32 frames = input->u32ValidFrameCount;
        output->u32ValidFrameCount = frames;
        if (frames == 0) {
            return;
        }
        const bool inputIsValid = input->u32BufferFlags == BUFFER_VALID;
        if (frames > maxFrames_) {
            lastProcessStatus_.store(DSPMonitorAPOStatusBufferTooLarge, std::memory_order_relaxed);
            return;
        }
        if (inputIsValid && input->pBuffer == 0) {
            lastProcessStatus_.store(DSPMonitorAPOStatusInvalidArgument, std::memory_order_relaxed);
            return;
        }

        const size_t sampleCount = static_cast<size_t>(frames) * channels_;
        const float* source = nullptr;
        float* destination = nullptr;
        if (isPcm16_) {
            const auto* pcmInput = reinterpret_cast<const INT16*>(input->pBuffer);
            if (inputIsValid) {
                for (size_t index = 0; index < sampleCount; ++index) {
                    conversionInput_[index] =
                        static_cast<float>(pcmInput[index]) / 32768.0f;
                }
            } else {
                std::fill_n(conversionInput_.data(), sampleCount, 0.0f);
            }
            source = conversionInput_.data();
            destination = conversionOutput_.data();
        } else {
            source = inputIsValid
                ? reinterpret_cast<const float*>(input->pBuffer)
                : silence_.data();
            destination = reinterpret_cast<float*>(output->pBuffer);
        }

        INT32 status = process_(processor, source, destination, frames);
        if (status == DSPMonitorAPOStatusSuccess && isPcm16_) {
            auto* pcmOutput = reinterpret_cast<INT16*>(output->pBuffer);
            for (size_t index = 0; index < sampleCount; ++index) {
                const float sample = conversionOutput_[index];
                if (!std::isfinite(sample)) {
                    status = DSPMonitorAPOStatusProcessingFailure;
                    break;
                }
                if (sample <= -1.0f) {
                    pcmOutput[index] = INT16_MIN;
                } else if (sample >= 1.0f) {
                    pcmOutput[index] = INT16_MAX;
                } else {
                    const float scaled = sample * 32768.0f;
                    const INT32 rounded = scaled >= 0.0f
                        ? static_cast<INT32>(scaled + 0.5f)
                        : static_cast<INT32>(scaled - 0.5f);
                    pcmOutput[index] = static_cast<INT16>(rounded);
                }
            }
        }
        lastProcessStatus_.store(status, std::memory_order_relaxed);
        if (status != DSPMonitorAPOStatusSuccess) {
            return;
        }
        successfulProcessCalls_.fetch_add(1, std::memory_order_relaxed);
        output->u32BufferFlags = BUFFER_VALID;
    }

private:
    HRESULT CreateDSPProcessor(
        const std::string& json,
        INT32 sampleRate,
        UINT32 channels,
        UINT32 maxFrames,
        void** processor) noexcept {
        if (processor == nullptr) {
            return E_POINTER;
        }
        *processor = nullptr;
        const INT32 status = create_(
            json.c_str(),
            sampleRate,
            static_cast<INT32>(channels),
            static_cast<INT32>(maxFrames),
            processor);
        if (status == DSPMonitorAPOStatusSuccess && *processor != nullptr) {
            return S_OK;
        }
        if (*processor != nullptr) {
            destroy_(*processor);
            *processor = nullptr;
        }

        char message[128]{};
        StringCchPrintfA(
            message, std::size(message),
            "DSPMonitor APO: pipeline creation failed (bridge status %ld)\n", status);
        OutputDebugStringA(message);
        return status == DSPMonitorAPOStatusInvalidConfiguration
            ? HRESULT_FROM_WIN32(ERROR_INVALID_DATA)
            : E_FAIL;
    }

    HRESULT StartConfigWatcher() {
        std::filesystem::path directory;
        try {
            const HRESULT result = GetConfigurationDirectory(directory);
            if (FAILED(result)) {
                return result;
            }
        } catch (const std::bad_alloc&) {
            return E_OUTOFMEMORY;
        } catch (const std::filesystem::filesystem_error&) {
            return HRESULT_FROM_WIN32(ERROR_PATH_NOT_FOUND);
        }

        configDirectory_ = CreateFileW(
            directory.c_str(),
            FILE_LIST_DIRECTORY,
            FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
            nullptr,
            OPEN_EXISTING,
            FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OVERLAPPED,
            nullptr);
        if (configDirectory_ == INVALID_HANDLE_VALUE) {
            return HRESULT_FROM_WIN32(GetLastError());
        }

        watcherStopEvent_ = CreateEventW(nullptr, TRUE, FALSE, nullptr);
        if (watcherStopEvent_ == nullptr) {
            const HRESULT result = HRESULT_FROM_WIN32(GetLastError());
            StopConfigWatcher();
            return result;
        }
        watcherChangeEvent_ = CreateEventW(nullptr, TRUE, FALSE, nullptr);
        if (watcherChangeEvent_ == nullptr) {
            const HRESULT result = HRESULT_FROM_WIN32(GetLastError());
            StopConfigWatcher();
            return result;
        }
        watcherReadyEvent_ = CreateEventW(nullptr, TRUE, FALSE, nullptr);
        if (watcherReadyEvent_ == nullptr) {
            const HRESULT result = HRESULT_FROM_WIN32(GetLastError());
            StopConfigWatcher();
            return result;
        }

        watcherStartupResult_.store(E_PENDING, std::memory_order_relaxed);
        try {
            watcherThread_ = std::thread(&DSPMonitorAPO::WatchConfiguration, this);
        } catch (const std::bad_alloc&) {
            StopConfigWatcher();
            return E_OUTOFMEMORY;
        } catch (const std::system_error& error) {
            const HRESULT result = HRESULT_FROM_WIN32(
                static_cast<DWORD>(error.code().value()));
            StopConfigWatcher();
            return result;
        }
        const DWORD wait = WaitForSingleObject(watcherReadyEvent_, 5000);
        if (wait != WAIT_OBJECT_0) {
            const HRESULT result = wait == WAIT_TIMEOUT
                ? HRESULT_FROM_WIN32(ERROR_TIMEOUT)
                : HRESULT_FROM_WIN32(GetLastError());
            StopConfigWatcher();
            return result;
        }
        const HRESULT result = watcherStartupResult_.load(std::memory_order_acquire);
        if (FAILED(result)) {
            StopConfigWatcher();
            return result;
        }
        return S_OK;
    }

    void StopConfigWatcher() noexcept {
        if (watcherStopEvent_ != nullptr) {
            SetEvent(watcherStopEvent_);
        }
        if (watcherThread_.joinable()) {
            watcherThread_.join();
        }
        if (watcherChangeEvent_ != nullptr) {
            CloseHandle(watcherChangeEvent_);
            watcherChangeEvent_ = nullptr;
        }
        if (watcherStopEvent_ != nullptr) {
            CloseHandle(watcherStopEvent_);
            watcherStopEvent_ = nullptr;
        }
        if (watcherReadyEvent_ != nullptr) {
            CloseHandle(watcherReadyEvent_);
            watcherReadyEvent_ = nullptr;
        }
        if (configDirectory_ != INVALID_HANDLE_VALUE) {
            CloseHandle(configDirectory_);
            configDirectory_ = INVALID_HANDLE_VALUE;
        }
    }

    void WatchConfiguration() noexcept {
        try {
            WatchConfigurationLoop();
        } catch (const std::bad_alloc&) {
            CompleteWatcherStartup(E_OUTOFMEMORY);
            OutputDebugStringW(L"DSPMonitor APO: config watcher ran out of memory\n");
        } catch (const std::filesystem::filesystem_error&) {
            CompleteWatcherStartup(HRESULT_FROM_WIN32(ERROR_PATH_NOT_FOUND));
            OutputDebugStringW(L"DSPMonitor APO: config watcher encountered a filesystem error\n");
        }
    }

    void CompleteWatcherStartup(HRESULT result) noexcept {
        if (watcherStartupResult_.load(std::memory_order_relaxed) == E_PENDING) {
            watcherStartupResult_.store(result, std::memory_order_release);
            SetEvent(watcherReadyEvent_);
        }
    }

    void WatchConfigurationLoop() {
        alignas(FILE_NOTIFY_INFORMATION) std::array<BYTE, 8192> buffer{};
        bool startupComplete = false;
        bool processActivityLogged = false;
        bool noProcessActivityLogged = false;
        UINT32 timeoutPolls = 0;
        LogDiagnostic(L"config watcher thread started");
        while (true) {
            if (!ResetEvent(watcherChangeEvent_)) {
                const DWORD error = GetLastError();
                if (!startupComplete) {
                    CompleteWatcherStartup(HRESULT_FROM_WIN32(error));
                }
                LogWatcherError(error);
                return;
            }
            OVERLAPPED overlapped{};
            overlapped.hEvent = watcherChangeEvent_;
            const BOOL started = ReadDirectoryChangesW(
                configDirectory_,
                buffer.data(),
                static_cast<DWORD>(buffer.size()),
                FALSE,
                FILE_NOTIFY_CHANGE_FILE_NAME | FILE_NOTIFY_CHANGE_LAST_WRITE |
                    FILE_NOTIFY_CHANGE_SIZE,
                nullptr,
                &overlapped,
                nullptr);
            const DWORD startError = started ? ERROR_SUCCESS : GetLastError();
            if (!started && startError != ERROR_IO_PENDING) {
                const DWORD error = startError;
                if (WaitForSingleObject(watcherStopEvent_, 0) == WAIT_OBJECT_0) {
                    return;
                }
                if (!startupComplete) {
                    CompleteWatcherStartup(HRESULT_FROM_WIN32(error));
                }
                LogWatcherError(error);
                return;
            }
            if (!startupComplete) {
                CompleteWatcherStartup(S_OK);
                startupComplete = true;
            }
            ReloadConfiguration();

            const HANDLE events[] = {watcherStopEvent_, watcherChangeEvent_};
            const DWORD wait = WaitForMultipleObjects(
                static_cast<DWORD>(std::size(events)), events, FALSE, 1000);
            if (wait == WAIT_TIMEOUT) {
                ++timeoutPolls;
                const UINT32 processCalls = processCalls_.load(std::memory_order_relaxed);
                if (!processActivityLogged && processCalls != 0) {
                    wchar_t message[160]{};
                    StringCchPrintfW(
                        message, std::size(message),
                        L"APOProcess observed: %lu calls, %lu successful",
                        processCalls,
                        successfulProcessCalls_.load(std::memory_order_relaxed));
                    LogDiagnostic(message);
                    processActivityLogged = true;
                } else if (!noProcessActivityLogged && timeoutPolls >= 5 && processCalls == 0) {
                    LogDiagnostic(L"no APOProcess calls observed after 5 seconds");
                    noProcessActivityLogged = true;
                }
                continue;
            }
            if (wait == WAIT_OBJECT_0) {
                if (!CancelIoEx(configDirectory_, &overlapped) &&
                    GetLastError() != ERROR_NOT_FOUND) {
                    LogWatcherError(GetLastError());
                }
                DWORD ignored = 0;
                if (!GetOverlappedResult(configDirectory_, &overlapped, &ignored, TRUE) &&
                    GetLastError() != ERROR_OPERATION_ABORTED) {
                    LogWatcherError(GetLastError());
                }
                return;
            }
            if (wait != WAIT_OBJECT_0 + 1) {
                LogWatcherError(wait == WAIT_FAILED ? GetLastError() : ERROR_INVALID_STATE);
                return;
            }

            DWORD bytes = 0;
            bool reload = false;
            if (!GetOverlappedResult(configDirectory_, &overlapped, &bytes, FALSE)) {
                const DWORD error = GetLastError();
                if (error == ERROR_NOTIFY_ENUM_DIR) {
                    reload = true;
                } else if (error == ERROR_OPERATION_ABORTED &&
                           WaitForSingleObject(watcherStopEvent_, 0) == WAIT_OBJECT_0) {
                    return;
                } else {
                    LogWatcherError(error);
                    return;
                }
            } else {
                reload = ConfigurationChanged(buffer.data(), bytes);
            }

            if (reload) {
                Sleep(1000);
                ReloadConfiguration();
            }
        }
    }

    static bool ConfigurationChanged(const BYTE* buffer, DWORD bytes) noexcept {
        if (bytes == 0) {
            return true;
        }
        DWORD offset = 0;
        while (offset + sizeof(FILE_NOTIFY_INFORMATION) <= bytes) {
            const auto* notification = reinterpret_cast<const FILE_NOTIFY_INFORMATION*>(
                buffer + offset);
            if (notification->FileNameLength % sizeof(wchar_t) == 0) {
                const int nameLength = static_cast<int>(
                    notification->FileNameLength / sizeof(wchar_t));
                if (CompareStringOrdinal(
                        notification->FileName,
                        nameLength,
                        L"config.json",
                        11,
                        TRUE) == CSTR_EQUAL) {
                    return true;
                }
            }
            if (notification->NextEntryOffset == 0 ||
                notification->NextEntryOffset > bytes - offset) {
                break;
            }
            offset += notification->NextEntryOffset;
        }
        return false;
    }

    void ReloadConfiguration() noexcept {
        std::string json;
        HRESULT result = E_FAIL;
        try {
            result = ReadConfiguration(json);
        } catch (const std::bad_alloc&) {
            result = E_OUTOFMEMORY;
        } catch (const std::filesystem::filesystem_error&) {
            result = HRESULT_FROM_WIN32(ERROR_PATH_NOT_FOUND);
        }
        if (FAILED(result)) {
            LogDiagnosticResult(L"config read", result);
            wchar_t message[160]{};
            StringCchPrintfW(
                message, std::size(message),
                L"DSPMonitor APO: config reload failed (HRESULT 0x%08lX); keeping current pipeline\n",
                static_cast<unsigned long>(result));
            OutputDebugStringW(message);
            return;
        }
        if (json == activeConfigJSON_) {
            return;
        }

        void* replacement = nullptr;
        result = CreateDSPProcessor(json, sampleRate_, channels_, maxFrames_, &replacement);
        if (FAILED(result)) {
            LogDiagnosticResult(L"replacement pipeline creation", result);
            OutputDebugStringW(
                L"DSPMonitor APO: rejected config.json; keeping current pipeline\n");
            return;
        }
        if (WaitForSingleObject(watcherStopEvent_, 0) == WAIT_OBJECT_0) {
            destroy_(replacement);
            return;
        }

        void* previous = processor_.exchange(replacement, std::memory_order_seq_cst);
        while (activeCallbacks_.load(std::memory_order_seq_cst) != 0) {
            Sleep(1);
        }
        if (previous != nullptr) {
            destroy_(previous);
        }
        activeConfigJSON_.swap(json);
        LogDiagnostic(L"updated config pipeline applied");
        OutputDebugStringW(L"DSPMonitor APO: applied updated config.json pipeline\n");
    }

    void ReleaseProcessor() noexcept {
        StopConfigWatcher();
        void* processor = processor_.exchange(nullptr, std::memory_order_seq_cst);
        while (activeCallbacks_.load(std::memory_order_seq_cst) != 0) {
            Sleep(1);
        }
        if (processor != nullptr && destroy_ != nullptr) {
            destroy_(processor);
        }
        if (bridgeModule_ != nullptr) {
            FreeLibrary(bridgeModule_);
            bridgeModule_ = nullptr;
        }
        create_ = nullptr;
        process_ = nullptr;
        destroy_ = nullptr;
        activeConfigJSON_.clear();
    }

    IUnknown* outerUnknown_ = nullptr;
    NonDelegatingUnknown innerUnknown_;
    std::atomic<ULONG> references_{1};
    std::atomic<void*> processor_{nullptr};
    std::atomic<UINT32> activeCallbacks_{0};
    std::atomic<UINT32> processCalls_{0};
    std::atomic<UINT32> successfulProcessCalls_{0};
    HMODULE bridgeModule_ = nullptr;
    ApoCreateFunction create_ = nullptr;
    ApoProcessFunction process_ = nullptr;
    ApoDestroyFunction destroy_ = nullptr;
    HANDLE configDirectory_ = INVALID_HANDLE_VALUE;
    HANDLE watcherStopEvent_ = nullptr;
    HANDLE watcherChangeEvent_ = nullptr;
    HANDLE watcherReadyEvent_ = nullptr;
    std::atomic<HRESULT> watcherStartupResult_{E_PENDING};
    std::thread watcherThread_;
    std::string activeConfigJSON_;
    UINT32 maxFrames_ = 0;
    UINT32 channels_ = 0;
    INT32 sampleRate_ = 0;
    bool isPcm16_ = false;
    bool initialized_ = false;
    bool locked_ = false;
    std::vector<float> silence_;
    std::vector<float> conversionInput_;
    std::vector<float> conversionOutput_;
    std::atomic<INT32> lastProcessStatus_{DSPMonitorAPOStatusSuccess};
};

class APOClassFactory final : public IClassFactory {
public:
    APOClassFactory() {
        g_liveObjects.fetch_add(1, std::memory_order_relaxed);
        LogDiagnostic(L"Class factory constructed");
    }

    ~APOClassFactory() {
        g_liveObjects.fetch_sub(1, std::memory_order_relaxed);
    }

    HRESULT STDMETHODCALLTYPE QueryInterface(REFIID iid, void** object) override {
        if (object == nullptr) {
            return E_POINTER;
        }
        *object = nullptr;
        if (iid != IID_IUnknown && iid != IID_IClassFactory) {
            return E_NOINTERFACE;
        }
        *object = static_cast<IClassFactory*>(this);
        AddRef();
        return S_OK;
    }

    ULONG STDMETHODCALLTYPE AddRef() override {
        return references_.fetch_add(1, std::memory_order_relaxed) + 1;
    }

    ULONG STDMETHODCALLTYPE Release() override {
        const ULONG remaining = references_.fetch_sub(1, std::memory_order_acq_rel) - 1;
        if (remaining == 0) {
            delete this;
        }
        return remaining;
    }

    HRESULT STDMETHODCALLTYPE CreateInstance(
        IUnknown* outer, REFIID iid, void** object) override {
        LogDiagnostic(L"Class factory CreateInstance called");
        if (outer != nullptr && iid != __uuidof(IUnknown)) {
            LogDiagnosticResult(L"CreateInstance aggregation", CLASS_E_NOAGGREGATION);
            return CLASS_E_NOAGGREGATION;
        }
        if (object == nullptr) {
            return E_POINTER;
        }
        *object = nullptr;

        auto* apo = new (std::nothrow) DSPMonitorAPO(outer);
        if (apo == nullptr) {
            return E_OUTOFMEMORY;
        }
        if (outer != nullptr) {
            *object = static_cast<IUnknown*>(&apo->innerUnknown_);
            LogDiagnostic(L"Class factory aggregation succeeded");
            return S_OK;
        }
        const HRESULT result = apo->NonDelegatingQueryInterface(iid, object);
        apo->NonDelegatingRelease();
        if (FAILED(result)) {
            LogDiagnosticResult(L"CreateInstance QueryInterface", result);
        }
        return result;
    }

    HRESULT STDMETHODCALLTYPE LockServer(BOOL lock) override {
        if (lock) {
            g_serverLocks.fetch_add(1, std::memory_order_relaxed);
        } else {
            g_serverLocks.fetch_sub(1, std::memory_order_relaxed);
        }
        return S_OK;
    }

private:
    std::atomic<ULONG> references_{1};
};

HRESULT GetClsidKeyPath(wchar_t* path, size_t count) {
    wchar_t clsid[40]{};
    if (StringFromGUID2(CLSID_DSPMonitorAPO, clsid, static_cast<int>(std::size(clsid))) == 0) {
        return E_FAIL;
    }
    const HRESULT result = StringCchPrintfW(
        path, count, L"CLSID\\%s\\InprocServer32", clsid);
    return result;
}

} // namespace

STDAPI DllGetClassObject(REFCLSID clsid, REFIID iid, LPVOID FAR* object) {
    LogDiagnostic(L"DllGetClassObject called");
    if (clsid != CLSID_DSPMonitorAPO) {
        LogDiagnostic(L"DllGetClassObject received an unrecognized CLSID");
        return CLASS_E_CLASSNOTAVAILABLE;
    }
    if (object == nullptr) {
        return E_POINTER;
    }

    auto* factory = new (std::nothrow) APOClassFactory();
    if (factory == nullptr) {
        return E_OUTOFMEMORY;
    }
    const HRESULT result = factory->QueryInterface(iid, object);
    factory->Release();
    if (FAILED(result)) {
        LogDiagnosticResult(L"DllGetClassObject QueryInterface", result);
    }
    return result;
}

STDAPI DllCanUnloadNow(void) {
    return g_liveObjects.load(std::memory_order_acquire) == 0 &&
            g_serverLocks.load(std::memory_order_acquire) == 0
        ? S_OK
        : S_FALSE;
}

STDAPI DllRegisterServer(void) {
    wchar_t keyPath[128]{};
    HRESULT result = GetClsidKeyPath(keyPath, std::size(keyPath));
    if (FAILED(result)) {
        return result;
    }

    HKEY key = nullptr;
    const LONG createResult = RegCreateKeyExW(
        HKEY_CLASSES_ROOT, keyPath, 0, nullptr, REG_OPTION_NON_VOLATILE, KEY_WRITE, nullptr,
        &key, nullptr);
    if (createResult != ERROR_SUCCESS) {
        return HRESULT_FROM_WIN32(createResult);
    }

    wchar_t modulePath[MAX_PATH]{};
    const DWORD pathLength = GetModuleFileNameW(g_module, modulePath, std::size(modulePath));
    if (pathLength == 0 || pathLength >= std::size(modulePath)) {
        result = HRESULT_FROM_WIN32(GetLastError());
    } else {
        const DWORD byteCount = static_cast<DWORD>((pathLength + 1) * sizeof(wchar_t));
        LONG setResult = RegSetValueExW(
            key, nullptr, 0, REG_SZ, reinterpret_cast<const BYTE*>(modulePath), byteCount);
        if (setResult == ERROR_SUCCESS) {
            constexpr wchar_t threadingModel[] = L"Both";
            setResult = RegSetValueExW(
                key, L"ThreadingModel", 0, REG_SZ,
                reinterpret_cast<const BYTE*>(threadingModel), sizeof(threadingModel));
        }
        result = setResult == ERROR_SUCCESS ? S_OK : HRESULT_FROM_WIN32(setResult);
    }
    RegCloseKey(key);
    if (FAILED(result)) {
        return result;
    }

    APO_REG_PROPERTIES registeredProperties{};
    result = GetAPOProperties(CLSID_DSPMonitorAPO, &registeredProperties);
    if (SUCCEEDED(result)) {
        return S_OK;
    }

    result = RegisterAPO(&g_apoProperties);
    if (FAILED(result)) {
        RegDeleteTreeW(HKEY_CLASSES_ROOT, keyPath);
    }
    return result;
}

STDAPI DllUnregisterServer(void) {
    wchar_t clsid[40]{};
    if (StringFromGUID2(CLSID_DSPMonitorAPO, clsid, static_cast<int>(std::size(clsid))) == 0) {
        return E_FAIL;
    }

    wchar_t keyPath[64]{};
    HRESULT result =
        StringCchPrintfW(keyPath, std::size(keyPath), L"CLSID\\%s", clsid);
    if (FAILED(result)) {
        return result;
    }
    result = UnregisterAPO(CLSID_DSPMonitorAPO);
    if (FAILED(result)) {
        return result;
    }
    const LONG deleteResult = RegDeleteTreeW(HKEY_CLASSES_ROOT, keyPath);
    return deleteResult == ERROR_SUCCESS || deleteResult == ERROR_FILE_NOT_FOUND
        ? S_OK
        : HRESULT_FROM_WIN32(deleteResult);
}

BOOL WINAPI DllMain(HINSTANCE instance, DWORD reason, LPVOID) {
    if (reason == DLL_PROCESS_ATTACH) {
        g_module = instance;
        DisableThreadLibraryCalls(instance);
    }
    return TRUE;
}
