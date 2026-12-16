#define WIN32_LEAN_AND_MEAN
#define NOMINMAX
#include <Windows.h>
#include <AudioEngineBaseAPO.h>

#include <atomic>
#include <iostream>

namespace {

const CLSID CLSID_DSPMonitorAPO = {
    0x4e8d9f72, 0x3985, 0x4f5c, {0xa8, 0x11, 0x5d, 0x2d, 0x4b, 0x93, 0x70, 0x61}};

using GetClassObjectFunction =
    HRESULT(STDAPICALLTYPE*)(REFCLSID, REFIID, void**);

class TestOuter final : public IUnknown {
public:
    HRESULT STDMETHODCALLTYPE QueryInterface(REFIID iid, void** object) override {
        if (object == nullptr) {
            return E_POINTER;
        }
        *object = nullptr;
        if (iid == IID_IUnknown) {
            *object = static_cast<IUnknown*>(this);
            AddRef();
            return S_OK;
        }
        return inner_ == nullptr
            ? E_NOINTERFACE
            : inner_->QueryInterface(iid, object);
    }

    ULONG STDMETHODCALLTYPE AddRef() override {
        return references_.fetch_add(1, std::memory_order_relaxed) + 1;
    }

    ULONG STDMETHODCALLTYPE Release() override {
        return references_.fetch_sub(1, std::memory_order_relaxed) - 1;
    }

    void SetInner(IUnknown* inner) noexcept {
        inner_ = inner;
    }

    ULONG ReferenceCount() const noexcept {
        return references_.load(std::memory_order_relaxed);
    }

private:
    std::atomic<ULONG> references_{1};
    IUnknown* inner_ = nullptr;
};

bool Check(HRESULT result, const wchar_t* operation) {
    if (SUCCEEDED(result)) {
        return true;
    }
    std::wcerr << operation << L" failed (HRESULT 0x"
               << std::hex << static_cast<unsigned long>(result) << L").\n";
    return false;
}

} // namespace

int wmain(int argc, wchar_t** argv) {
    if (argc != 2) {
        std::wcerr << L"Usage: WindowsAPOAggregationTest.exe <APO DLL path>\n";
        return 2;
    }

    HMODULE module = LoadLibraryW(argv[1]);
    if (module == nullptr) {
        std::wcerr << L"Unable to load APO DLL.\n";
        return 1;
    }

    auto getClassObject = reinterpret_cast<GetClassObjectFunction>(
        GetProcAddress(module, "DllGetClassObject"));
    IClassFactory* factory = nullptr;
    IUnknown* inner = nullptr;
    IAudioProcessingObject* apo = nullptr;
    IUnknown* controllingUnknown = nullptr;
    HRESULT result = getClassObject == nullptr
        ? HRESULT_FROM_WIN32(ERROR_PROC_NOT_FOUND)
        : getClassObject(
              CLSID_DSPMonitorAPO, IID_IClassFactory,
              reinterpret_cast<void**>(&factory));
    bool passed = Check(result, L"DLL class factory lookup");

    TestOuter outer;
    if (passed) {
        result = factory->CreateInstance(
            &outer, IID_IUnknown, reinterpret_cast<void**>(&inner));
        passed = Check(result, L"Aggregated instance creation");
    }
    if (passed) {
        outer.SetInner(inner);
        result = outer.QueryInterface(
            __uuidof(IAudioProcessingObject),
            reinterpret_cast<void**>(&apo));
        passed = Check(result, L"Aggregated APO interface query");
    }
    if (passed && outer.ReferenceCount() != 2) {
        std::wcerr << L"Aggregated interface query did not retain the outer object.\n";
        passed = false;
    }
    if (passed) {
        result = apo->QueryInterface(
            IID_IUnknown, reinterpret_cast<void**>(&controllingUnknown));
        passed = Check(result, L"Controlling IUnknown query");
    }
    if (passed && controllingUnknown != static_cast<IUnknown*>(&outer)) {
        std::wcerr << L"Aggregated interface did not return the controlling IUnknown.\n";
        passed = false;
    }
    if (controllingUnknown != nullptr) {
        controllingUnknown->Release();
    }
    if (apo != nullptr) {
        apo->Release();
    }
    if (passed && outer.ReferenceCount() != 1) {
        std::wcerr << L"Aggregated interface release did not balance the outer reference.\n";
        passed = false;
    }
    if (inner != nullptr) {
        outer.SetInner(nullptr);
        inner->Release();
    }
    if (factory != nullptr) {
        factory->Release();
    }
    FreeLibrary(module);

    if (passed) {
        std::wcout << L"COM aggregation smoke test passed.\n";
        return 0;
    }
    return 1;
}
