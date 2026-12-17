# DSPMonitor

DSPMonitor is a digital signal processing engine for macOS (CoreAudio), Linux (PipeWire), and Windows (Audio Processing Object). On macOS, it provides a native SwiftUI app that captures a CoreAudio output device with a Process Tap, runs the audio through the DSP pipeline, and sends the processed audio to the output. On Linux, it runs as a headless daemon (`dspmonitor`) that WirePlumber inserts as a filter in front of your output device, so everything played on that device is processed. On Windows, an endpoint effects APO processes shared-mode playback on a selected render endpoint.


## Requirements

### macOS
- macOS 26 or later
- Swift 6.2 or later (the package uses strict memory safety)
- A CoreAudio output device with at least two channels

### Linux (PipeWire)
- Swift 6.2 or later
- PipeWire (`libpipewire-0.3-dev` / `pipewire-devel`) and WirePlumber
- FFTW (`libfftw3-dev` / `fftw-devel`)

### Windows (ARM64 development)
- Swift 6.2 or later for `aarch64-unknown-windows-msvc`
- Visual Studio C++ tools and the Windows SDK
- FFTW from vcpkg (`fftw3:arm64-windows`)
- The Microsoft Visual C++ ARM64 runtime

## Building

```bash
make                          # macOS: builds DSPMonitor.app | Linux: builds dspmonitor
```

Install FFTW for the Windows ARM64 target with vcpkg:

```powershell
& "$env:USERPROFILE\vcpkg\vcpkg.exe" install fftw3:arm64-windows
```

Build the DSP bridge, COM APO, and endpoint installer from PowerShell. The
script locates Visual Studio, builds the Swift pipeline in release mode, and
packages the Swift and FFTW runtime DLLs:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass `
  -File .\Sources\WindowsAPO\build.ps1
```

The APO DLL is linked without an embedded manifest because protected AudioDG
does not load APOs that contain one.

To run the Swift tests on Windows, pass vcpkg's header/library paths and add
its DLL directory to `PATH`:

```powershell
$fftw = Join-Path $env:USERPROFILE 'vcpkg\installed\arm64-windows'
$env:PATH = "$fftw\bin;$env:PATH"
swift test -Xcc "-I$fftw\include" -Xlinker "/LIBPATH:$fftw\lib"
```

Copy the complete `.build\out\Products\Release-windows-aarch64` directory to a
permanent location, such as `C:\Program Files\DSPMonitor`. Do not register the
APO from a user-profile directory: AudioDG runs as `LOCAL SERVICE` and must be
able to read the APO and its adjacent Swift/FFTW DLLs. From an elevated
PowerShell terminal in the deployment directory, run:

```powershell
.\DSPMonitorAPOInstaller.exe install
```

Choose the render endpoint to process. If it already has an endpoint effect,
the installer asks before replacing it and saves a backup. The installer
creates `%ProgramData%\DSPMonitor\config.json` with an empty pipeline if no
config exists; edit that file to configure filters. The APO watches the config
directory and builds changed pipelines off the audio thread, switching at a
block boundary after successful validation. Invalid or partially written
configs leave the current pipeline active. To uninstall, run
`.\DSPMonitorAPOInstaller.exe restore` for each endpoint where DSPMonitor was
installed. Then run `.\DSPMonitorAPOInstaller.exe unregister` to remove its
COM registration; it refuses while any endpoint backup remains. EFX is
endpoint-wide for shared-mode playback; exclusive-mode streams may bypass the
Windows audio engine and this APO. After installing or restoring an endpoint
effect, restart Windows Audio or reboot so the audio engine reloads the
endpoint effects. For endpoints installed with an older installer that only
marked the endpoint as attached, run `restore` and then `install` with the
current installer before restarting the audio engine. The installer registers
the EFX for the default processing mode and preserves/restores any previous EFX
mode list. On Windows 10 version 1803 and later, it uses the CompositeFX
endpoint-effect list and preserves/restores that list; older Windows versions
use the legacy EFX property.

### Other Build Commands
```bash
make build                    # Compiles the binary without packaging
make install                  # macOS: copies to /Applications/ | Linux: installs binary, config & systemd service
make test                     # Runs tests (Pure Swift engine only)
make bench                    # Runs benchmarks (Pure Swift engine only)
make clean                    # Removes all build artifacts
```

## Linux PipeWire Backend

On Linux, `dspmonitor` runs as a WirePlumber *smart filter* on one output
device (a USB DAC, say). There is no extra device to pick: you choose the DAC
in your desktop's Sound Settings as usual, and WirePlumber routes everything
sent to it through DSPMonitor first. The DAC keeps its own volume control, and
`wpctl status` lists DSPMonitor under *Filters*.

```
 apps ──▶ USB DAC (as chosen in Sound Settings)
             │  WirePlumber inserts the filter in front of the DAC
             ▼
   capture pw_stream (Audio/Sink, filter.smart)
             │  RenderEngine.render ──▶ Pipeline.process ──▶ SampleRing
             ▼
   playback pw_stream (passive, triggered by the capture side)
             │
             ▼
          USB DAC
```

- **Which device**: `device.name` is matched against a sink's description (as
  shown in Sound Settings) or its `node.name`; `dspmonitor --list-devices`
  prints both. Without a name, the filter follows the default sink and moves
  when the default changes.
- **Format follows the graph**: the filter has the DAC's channel count and
  channel positions, and runs at whatever rate the PipeWire graph runs at.
  When the rate changes (for example, PipeWire switches to 44.1 kHz for a
  44.1 kHz stream, or `clock.force-rate` is set), the pipeline is rebuilt for
  the new rate while the streams keep running. When the channel count changes
  (a new card profile, say), the streams are reopened.
- **Hot-plug**: if the DAC goes away, the engine retries about once a second
  and starts again when the DAC comes back.
- **Automatic startup**: `make install` installs:
  - `~/.local/bin/dspmonitor`
  - `~/.config/systemd/user/dspmonitor.service`
  - `~/.config/dspmonitor/config.json` (if not already present)
  and enables/starts `dspmonitor.service` via `systemctl --user`.
- **Live config hot-reload**: Edit `~/.config/dspmonitor/config.json` and save.
  `dspmonitor` watches the file with inotify (also through a symlink, and
  however the editor saves) and applies the change at once: filter, mixer and
  pipeline changes rebuild the pipeline while the streams keep running, and a
  device change reopens the streams. Invalid or half-edited JSON is rejected
  and the running configuration stays. `systemctl --user reload dspmonitor`
  (SIGHUP) re-reads the file on demand.

To record what actually reaches the DAC, link a recorder to the DAC's monitor
ports by hand (for example with `pw-link`). A monitor capture that is left to
WirePlumber is redirected to the filter's own monitor, which carries the
unprocessed signal.

### Minimal Linux Config (`~/.config/dspmonitor/config.json`)

```json
{
  "device": {
    "name": "USB DAC",
    "chunksize": 1024
  },
  "filters": {},
  "pipeline": []
}
```

The `device` section names one output device (omit `name` for the system
default) and the processing chunk size. Sample rate and channel count are not
configured: they are read from the device, and the engine follows the device
when either changes.

Because the format is only known at run time, filter names, mixer names (and
the step names that refer to them) and conv filenames may contain the tokens
`$samplerate$` and `$channels$`. They are replaced with the device's values
whenever the configuration is checked against and built for a format, so
`fir_$samplerate$` becomes `fir_44100` and `/path/to/filter_$samplerate$.raw`
becomes `/path/to/filter_44100.raw`. After a format change the configuration
is resolved again and picks up the files for the new rate.

### FFT Backend

The library's real FFT (`DSPFFT`) comes in double precision (`RealFFT<Double>`, used by convolution) and single precision (`RealFFT<Float>`, used by the spectrum analyzer). It uses vDSP from Accelerate on Apple platforms. On systems without Accelerate it uses [FFTW](https://www.fftw.org), linking both `libfftw3` and `libfftw3f` (`brew install fftw` or `apt install libfftw3-dev`). To build or test with FFTW on macOS, enable the `FFTW` package trait:

```bash
swift test --traits FFTW
```

FFTW is licensed under the GPL, so a binary built with FFTW is covered by the GPL. The default macOS build does not link FFTW.

## What You Can Do

DSPMonitor empowers you to take full control of your audio experience with a suite of professional-grade DSP features, inspired by high-end audio hardware like the RME ADI-2 DAC.

### Tailor Your Stereo Image
- **Stereo Width**: Adjust the stereo width from mono to extra-wide, or swap channels.
- **Mid/Side Processing**: Encode and decode mid/side signals to manipulate spatial information.
- **Phase Inversion**: Correct poorly mastered recordings by flipping the polarity of left, right, or both channels.

### Optimize for Headphones
- **Crossfeed**: Enjoy a more natural, speaker-like listening experience on headphones with 5 levels of customizable crossfeed.

### Precision Equalization
- **Visual EQ Editor**: Fine-tune your sound with an interactive frequency response graph. Drag handles to adjust bands directly.
- **AutoEq & CSV Support**: Import presets from AutoEq or EqualizerAPO to easily apply headphone or room corrections.
- **13 Filter Types**: Support for peaking, shelving, notch, and pass filters.
- **Graphic EQ**: 2 to 64 bands spread evenly in octaves over a frequency range you choose, each ±40 dB.
- **Convolution**: Import impulse responses (WAV, raw 64/32-bit float, 16/32-bit integer or text), one file per sample rate, and apply them as a pipeline stage. The stage uses the file matching the device rate, or the closest one.

### Restore and Protect
- **Loudness Compensation**: Automatically boost bass and treble at lower volumes to match human hearing curves (Fletcher-Munson).
- **Emphasis Control**: Fix bright old CDs recorded with pre-emphasis by applying the correct de-emphasis filter.
- **DC Protection**: Protect your speakers and headphones from harmful DC signals with a zero-latency high-pass filter at 7 Hz.

### Build Your Own Chain
- **Editable Pipeline**: Add, remove, rename and reorder stages from the sidebar. Stages of the same type can appear more than once.
- **Multichannel**: Each stage picks the channels it acts on, and stereo stages pick their left/right pair. A matrix mixer stage can change the channel count; the end of the chain is fitted to the output device automatically.
- **Split Width**: Widen or narrow only the high band above a crossover, keeping the bass centred.
- **Crossovers and Tilt**: A Biquad Combo stage builds Butterworth and Linkwitz-Riley crossovers, a tilt EQ, or an N-point parametric EQ (a low shelf, any number of peaks, and a high shelf).
- **Time Alignment**: A Delay stage delays chosen channels in ms, µs, s, samples or mm, with optional subsample precision.
- **Volume Faders**: A main volume plus four aux faders. A Volume stage applies an aux fader to the channels you choose, for example to trim a subwoofer or a pair of rear speakers, with smooth ramps and a level limit. Loudness compensation can follow any fader.
- **Live Editing**: Moving a slider updates the running chain without a restart, and filters keep their state, so there are no clicks or dropouts.

### Correct Your Room
- **Sweep Measurement**: Play a logarithmic sine sweep through your speakers and record it with a microphone, on any input and output device and channel. A REW-style `.frd`/`.txt` calibration file corrects for the mic.
- **Multi-Position Averaging**: Measure several listening positions and average them into one response.
- **Plots**: Magnitude, phase, impulse response, group delay and a waterfall (cumulative spectral decay) to see room resonances ring.
- **Target Curves**: Flat, B&K or Harman, shown with the measurement and the predicted result on the EQ graph.
- **Auto PEQ**: Fit peaking filters that bring the measurement to the target, and save them as an EQ preset.
- **FIR Correction**: Design a correction filter for every standard rate from 32 kHz up and save it as a convolution preset.
- **Subwoofer Assist**: Compare mains-only and sub-only measurements to suggest the sub delay and a crossover.

### See What You Hear
- **Meters and Scopes**: Peak/RMS level meters, a VU meter, a spectrum analyser, a spectroscope and a vector scope.
- **Signal Chain Overview**: The dashboard shows the stages in order, and a detailed graph of every channel, filter and mixer.
- **Mini Player**: Minimizing the main window opens a compact floating player with volume, mute and levels.

## Audio System Design

### Signal path

```
 apps ──▶ output device ──▶ process tap (muted, excludes DSPMonitor)
                                   │
                                   ▼  private aggregate device
                        ┌──────────────────────┐
  capture HAL IO thread │ RenderEngine.render  │  gather tap channels into
                        │   ├ silence detector │  fixed-size chunks
                        │   └ Pipeline.process │  volume → filters → mixers
                        └──────────┬───────────┘
                                   ▼
                     SampleRing  (lock-free SPSC FIFO, 8 chunks)
                                   │
                                   ▼
 playback HAL IO thread   PlaybackQueue → copy  ──▶ output device
```

1. **Capture.** `CoreAudioTap` creates a private process tap on the selected
   output device and wraps it in a private aggregate device. The tap mutes the
   device's original output and excludes DSPMonitor's own process, so only the
   processed signal is heard and playback is never captured again, even when
   capture and playback use the same device. A block-based IOProc on the
   aggregate device delivers each IO cycle to `RenderEngine.render` on the
   HAL's real-time thread.
2. **Chunking.** The tap delivers interleaved `Float32`. The render engine
   gathers the tapped channels into a planar `AudioChunk` of `Double`
   samples, `chunksize` frames long. Each full chunk is checked by the silence
   detector, then processed.
3. **Processing.** `Pipeline.process` applies the master volume, then runs the
   configured steps in order:
   - **Filter steps** run a chain of filters on one channel.
   - **Mixer steps** route and sum channels into the next working buffer.

   Filters are `gain`, `volume`, `loudness`, `delay`, `conv`, or a `biquads` cascade
   (13 biquad types, using the Audio EQ Cookbook formulas, in transposed direct form II with
   FMA). Adjacent biquads on the same channel, including ones from different
   pipeline steps, are merged into cascades of up to four sections. Each
   cascade runs in a single pass over the samples, with its state held in
   registers. A `BiquadCombo` (Butterworth and Linkwitz-Riley crossovers of
   any order, tilt, N-point PEQ, graphic EQ) expands into
   plain biquad sections when the pipeline is built. A `delay` is a ring
   buffer in ms, µs, s, samples or mm, with an optional Thiran all-pass for
   the fraction of a sample. A `conv` is an FIR filter with zero latency: uniformly
   partitioned overlap-add convolution, with one segment per chunk and
   one `RealFFT<Double>` forward and inverse transform per chunk. Its coefficients come
   inline, from one channel of a WAV file, or from a raw file (binary
   integer or float samples, or text). The channels of a step share one
   transformed impulse response.
4. **Hand-off.** The processed chunk is written to a `SampleRing`, a
   lock-free single-producer/single-consumer FIFO whose capacity is eight
   chunks. Frames that don't fit are dropped and counted.
5. **Playback.** A second IOProc, on the playback device's IO thread, copies
   whole cycles out of the ring into the device's buffers. If a full cycle
   isn't available yet, it plays silence and counts an underrun. While the
   silence detector reports silence, playback is paused: the ring is drained
   and the device outputs zeros.

There is no sample-rate conversion. The pipeline runs at the device's own
rate and channel count, read when the session opens. DSPMonitor never sets
the rate itself unless asked to (the app's Sample Rate picker); when the
device changes format, the engine rebuilds for the new one (see *Session
lifecycle and monitoring*).

### Threads and ownership

| Context | Runs | Touches |
|---|---|---|
| Capture HAL IO thread | `RenderEngine.render`, the pipeline | render state (try-lock), ring producer side, atomics |
| Playback HAL IO thread | `PlaybackStream` via `PlaybackQueue.beginCycle` | ring consumer side, atomics |
| `SwiftDSPEngine` actor | start/stop, config reload, 100 ms monitor | `EngineSession`, the control side of every mailbox |
| Main actor (app) | SwiftUI, `DSPEngineController`, `MonitoringController` | talks to the engine only through the `DSPEngine` actor facade |

Everything the IO threads see is `Sendable`, and the package builds in Swift 6
language mode with strict memory safety. There is no `@unchecked Sendable` and
no `Unmanaged`. Unsafe code is acknowledged with `unsafe` and confined to the
platform boundaries: on macOS `IOProc.swift`, `CoreAudioDevice.swift`,
`CoreAudioTap.swift` and `DeviceWatcher.swift`; on Linux
`PipeWireConnection.swift` and `PipeWireFilterStream.swift`, over the small C
shim in `Sources/CPipeWire`. The raw `AudioBufferList`
pointers are wrapped in non-copyable `InputBuffers` and `OutputBuffers` views
that expose bounds-checked spans and can't outlive the IO cycle.

### Real-time rules

Code on the IO threads must never allocate, block, log, or make system calls.
The design enforces this as follows:

- **Allocation happens up front.** `Pipeline.init` allocates every working
  buffer and all filter state. `Pipeline` and `AudioChunk` are uniquely owned
  value types mutated in place, so processing never triggers copy-on-write.
  Values that must be mutated inside an array are swapped out first, so a
  second reference never exists.
- **The IO thread never waits on a lock.** Shared mutable state sits behind a
  `Mutex` that the IO thread only *try*-locks (`withLockIfAvailable`). If the
  render state is busy, the cycle is skipped and counted rather than blocking.
  Everything else is `Atomic`, including the `SampleRing` cells and
  `ProcessingParameters`.
- **No ARC traffic in the inner loops.** Ring cells are reached through a
  `Span` over a borrowed array. Pipeline steps are plain indices. Filters move
  their payload out with `consume` instead of copying it, so the per-sample
  loops make no retain/release calls.
- **No logging.** The IO threads only bump counters, such as dropped frames,
  skipped cycles and underruns. The control side reads and logs them.
- **No per-sample function calls.** Small DSP kernels (`DSPOps`) are
  `@inline(__always)` loops rather than Accelerate calls, because the call
  overhead dominates at small chunk sizes such as 128 frames.

### Live control

- **Volume and mute.** These are atomics in `ProcessingParameters`. The
  master volume reads `targetVolume` once per chunk and publishes the applied
  value as `currentVolume`. Loudness compensation follows `currentVolume`,
  recomputing its shelf coefficients in place so the filter state is kept and
  nothing clicks.
- **Faders.** `ProcessingParameters` holds an atomic target volume,
  current volume and mute for each of five faders. One `VolumeFilter`
  type applies them all: the pipeline's built-in master volume follows
  Main, applying one ramp to every channel, and `Volume` filters follow
  Aux1 to Aux4 on the channels they are placed on, clamped to their
  `limit`. Every volume or mute change ramps linearly in amplitude, sample
  by sample (400 ms for Main, `ramp_time` for a Volume filter). A new
  pipeline starts at the faders' levels, and a rebuilt one continues the
  running ramps. Loudness follows the current volume of the fader its
  parameters name (Main by default).
- **Configuration changes.** The app builds a `DSPConfiguration` (device,
  filters, mixers, pipeline steps) and sends it
  as JSON.
  - If the device settings are unchanged, the engine builds a new `Pipeline`
    off the IO thread and posts it to a single-slot `pending` mailbox. At the
    start of a cycle, the IO thread swaps it in and parks the old pipeline in
    a `retired` slot, which the control side frees later. The device never
    restarts.
  - If the device settings change, the session is torn down and reopened.
- **Change classification.** `ConfigChange.between(old, new)` ranks the
  difference as `none`, `filterParameters`, `mixerParameters`, `pipeline` or
  `device`. Only `device` restarts the session; everything else becomes a
  pipeline swap.
- **State carry-over.** `FilterSlotRegistry` gives every filter instance a
  stable ID derived from its name and position (each section of a combo
  has its own, so a graphic EQ band keeps its state while another band is
  set to 0 dB). A delay keeps its buffer when its length is unchanged. A
  convolution keeps its pending tail when the chunk size is unchanged, and
  its input history when the segment count also matches. At
  the moment of the swap, the IO thread runs `Pipeline.adoptState`, a single merge pass over the
  sorted slot lists, which copies the running state of every instance that
  exists in both pipelines. A slider move therefore only changes
  coefficients. Each UI stage derives its filter and
  mixer names from a stable per-stage UUID prefix (for example
  `eq_1a2b3c4d_3`), which keeps names fixed across edits, reorders and
  renames.

### Pipeline stages

The app models the chain as an ordered list of `PipelineStage` values. Each
stage builds its own filters, mixers and steps for the channel count it
receives (`PipelineStage.build(channels:eqPresets:convPresets:sampleRate:)`),
and `PipelineStore` joins them. Imported impulse responses are stored as
`F64_LE` files under `~/Library/Application Support/DSPMonitor/IRs/`, and a
convolution stage reads the one for the live sample rate. If the final channel count differs from the playback device, an
`output_fit` mixer passes the matching channels through and silences the
rest. Stereo stages that need cross-channel maths (balance, width, mid/side,
crossfeed, split width) are built from mixers plus filters, and leave other
channels untouched. Saved stages from older versions, which had a fixed
chain, are migrated to the editable list on load.

### Telemetry

After each chunk, the IO thread stores per-channel RMS and peak levels
(before and after the pipeline) in atomics, and writes the samples into an
overwriting `HistoryRing`. Neither side waits or retries. The control side
snapshots the ring and computes the spectrum (a Hann-windowed FFT), the
scopes and the VU ballistics, away from the audio threads.

### Session lifecycle and monitoring

An `EngineSession` owns one run on one device format: the backend's
`AudioStream` (on macOS the tap's capture IOProc and the device's playback
IOProc), the `PlaybackQueue` between them, and the render engine. Playback
starts before capture, and capture stops before playback, so the producer
never feeds a stopped consumer.

Opening a session is two-stage. `ConfigLoader.parse` checks everything that
doesn't depend on the device; `ConfigLoader.validate(_:for:)` then walks the
channel count from the device's channels through every step and requires it
to end where it started, and `Pipeline(config:format:...)` checks the
rate-dependent filter parameters.

Every 100 ms, the `SwiftDSPEngine` actor checks the state the IO threads have
published:

- **Format changes.** The stream reports the device's live format. When it
  differs from the session's, the engine validates the configuration for
  the new format and, if the backend can follow it in place (PipeWire, for a
  rate change), swaps in a pipeline built for the new rate. Otherwise it
  reopens the session. The stop reason and status carry the new format, so
  the app follows along.
- **Reconnect.** A disconnected device ends the session with a device
  error. While a configuration is wanted but no session runs (device gone,
  or a format the configuration can't handle), the engine retries about
  once a second, skipping a format it has already failed at.
- **Faults.** The first processing error from the IO thread ends the session.
- **Stall watchdog.** If the capture IO cycle counter doesn't advance for
  500 ms, the engine reports `stalled` until data flows again.
- **Retired pipelines.** Pipelines swapped out by the IO thread are freed.
- **Glitch counters.** Underruns, dropped frames and skipped cycles are
  logged at most once a second.

The app polls `getStatus()` (at 10 Hz by default) for `running`, `paused`,
`stalled` or `inactive`, plus the stop reason.

Logging goes through `Logger` from the `DSPLogging` module, which sends each
record to a single process-wide handler. The app installs a handler that
buffers records and publishes them to the console view in batches at 10 Hz.

### Module layout

| Module | Path | Contents |
|---|---|---|
| `DSPConfig` | `Sources/Lib/Config` | Configuration schema, validation, log levels |
| `DSPAudio` | `Sources/Lib/Audio` | `AudioChunk`, `SampleRing`, `ProcessingParameters`, `DSPOps` kernels |
| `DSPFFT` | `Sources/Lib/FFT` | `RealFFT<Float/Double>`, a real FFT with vDSP and FFTW backends |
| `DSPLogging` | `Sources/Lib/Logging` | `Logger` and the log handler |
| `DSPFilters` | `Sources/Lib/Filters` | Biquads and cascades, gain, volume, loudness, delay, convolution |
| `DSPMixer` | `Sources/Lib/Mixer` | Channel routing and summing |
| `DSPPipeline` | `Sources/Lib/Pipeline` | Config parsing and the `Pipeline` graph |
| `DSPBackend` | `Sources/Lib/Backend` | CoreAudio: device queries, process tap, IOProcs, streams, watchers |
| `DSPEngine` | `Sources/Lib/Engine` | `RenderEngine` (real-time core), `EngineSession`, the `SwiftDSPEngine` actor |
| `DSPLib` | `Sources/DSPLib` | The `DSPEngine` actor facade the app uses |
| `DSPMonitor` | `Sources/DSPMonitor` | The SwiftUI app; `RoomCorrection/` holds measurement, analysis and filter design |

## Acknowledgments

- [CamillaDSP](https://github.com/HEnquist/camilladsp) by Henrik Enquist — Inspired
   by the problem space and configuration file format of CamillaDSP, this project
   does similar audio processing work, but contains **zero derived code** from it.
   From architecture to concrete implementation—including the audio engine and
   CoreAudio calls—everything is written independently and differs completely
   from CamillaDSP. Where standard math (such as biquad filtering) looks similar,
   it is simply textbook DSP formula rather than copied or adapted code.

- Audio EQ Cookbook by Robert Bristow-Johnson for biquad coefficient formulas

## License

See [LICENSE](LICENSE).
