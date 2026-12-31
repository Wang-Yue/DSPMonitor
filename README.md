# DSPMonitor

DSPMonitor is a real-time audio DSP engine written in Swift. It processes
everything your computer plays on one output device, using filters, mixers
and convolution described in a JSON configuration.

| Platform | Runs as | Processes |
|---|---|---|
| macOS | A SwiftUI app | One CoreAudio output device, captured with a process tap |
| Linux | A headless daemon (`dspmonitor`) | One output device, via a WirePlumber filter in front of it |
| Windows | An endpoint effect (APO) | Shared-mode playback on the playback devices you choose |

- [Install and run](#install-and-run): [macOS](#macos), [Linux](#linux), [Windows](#windows), [control app](#control-app-linux-and-windows)
- [Configuration](#configuration)
- [macOS app features](#macos-app-features)
- [Development](#development)
- [Architecture](#architecture)

## Install and run

### macOS

Requires macOS 26 or later, and a CoreAudio output device with at least two
channels.

Download the [latest macOS build](https://github.com/Wang-Yue/CamillaDSP-Monitor/releases/download/latest/DSPMonitor-macos.zip),
or build from source (requires Swift 6.2 or later):

```bash
make            # builds DSPMonitor.app in the repository
make run        # builds and opens it
make install    # copies it to /Applications
```

Pick the output device in the app. The pipeline is edited in the app, so no
config file is needed on macOS.

![macOS device selection and CoreAudio tap](docs/screenshots/macos-devices.png)

### Linux

Requires Swift 6.2 or later, PipeWire with WirePlumber, and FFTW:

```bash
sudo apt install libpipewire-0.3-dev libfftw3-dev pkg-config     # Debian/Ubuntu
sudo dnf install pipewire-devel fftw-devel pkgconf-pkg-config    # Fedora
# the control app also needs CMake and Qt 6:
sudo apt install cmake g++ qt6-base-dev qt6-multimedia-dev       # Debian/Ubuntu
sudo dnf install cmake gcc-c++ qt6-qtbase-devel qt6-qtmultimedia-devel  # Fedora
```

```bash
make            # builds .build/release/dspmonitor and the control app
make install    # installs both, and starts the daemon as a systemd user service
make GUI=0      # without the control app (and make install GUI=0)
```

`make install` installs:

- `~/.local/bin/dspmonitor`
- `~/.config/systemd/user/dspmonitor.service`
- `~/.config/systemd/user/dspmonitor@.service`, for [more devices](#more-than-one-device)
- `~/.config/dspmonitor/config.json` (only if it doesn't exist yet)
- `~/.local/bin/dspmonitor-gui`, the [control app](#control-app-linux-and-windows),
  with its menu entry and icon under `~/.local/share`

It then enables and starts the service with `systemctl --user`. Use
`make run` to run the daemon in the foreground instead.

`dspmonitor` runs as a WirePlumber *smart filter* on one output device (a USB
DAC, say). There is no extra device to pick. You choose the DAC in your
desktop's Sound Settings as usual, and WirePlumber routes everything sent to
it through DSPMonitor first. The DAC keeps its own volume control, and
`wpctl status` lists DSPMonitor under *Filters*.

| Command | Does |
|---|---|
| `dspmonitor` | Runs with `~/.config/dspmonitor/config.json` |
| `dspmonitor --config <path>` | Runs with another config file |
| `dspmonitor --instance <name>` | Runs a named instance for another device (see below) |
| `dspmonitor --list-devices` | Lists output devices with the names `device.name` can match |
| `dspmonitor --check [path]` | Checks a config without running it (see [Checking a config](#checking-a-config)) |
| `systemctl --user reload dspmonitor` | Re-reads the config file (SIGHUP) |
| `journalctl --user -u dspmonitor` | Shows the log |

#### More than one device

One daemon filters one sink. To process another one as well, run a named
instance next to the default daemon, one per extra sink:

```sh
systemctl --user enable --now dspmonitor@headphones.service
```

This runs `dspmonitor --instance headphones`, which has its own config
(`~/.config/dspmonitor/devices/headphones.json`, created on first start;
set its `device.name` to the sink), its own saved faders
(`devices/headphones.faders.json`) and its own
[shared control block](#shared-control-block). A name is up to 64 letters,
digits and `.-_`. A daemon will not start twice under one name, and will not
filter a sink another instance already filters.

To record what actually reaches the DAC, link a recorder to the DAC's monitor
ports by hand, for example with `pw-link`. If WirePlumber connects a monitor
capture, it uses the filter's own monitor, which carries the unprocessed
signal.

### Windows

Runs on Windows 10 version 1803 or later, x64 or ARM64, and needs the
Microsoft Visual C++ runtime for that architecture.

Download the latest prebuilt package for
[Windows x64](https://github.com/Wang-Yue/CamillaDSP-Monitor/releases/download/latest/DSPMonitor-windows-x64.zip)
or [Windows ARM64](https://github.com/Wang-Yue/CamillaDSP-Monitor/releases/download/latest/DSPMonitor-windows-arm64.zip),
or build from source. Building needs Swift 6.2
or later, the Visual Studio C++ tools, the Windows SDK and git, and for the
control app CMake and Qt 6 for the same architecture (with Qt Multimedia).
The build script fetches vcpkg and FFTW if needed, and finds Qt under
`C:\Qt` (or pass `-QtDir`).

**Build.** From PowerShell in the repository:

```powershell
powershell -ExecutionPolicy Bypass -File .\packaging\windows\build.ps1             # this PC's architecture
powershell -ExecutionPolicy Bypass -File .\packaging\windows\build.ps1 -Test       # also run the tests
powershell -ExecutionPolicy Bypass -File .\packaging\windows\build.ps1 -NoApp      # without the control app
powershell -ExecutionPolicy Bypass -File .\packaging\windows\build.ps1 -Arch x64 -NoApp  # cross-compile (x64 or arm64)
```

This builds one self-contained `DSPMonitorAPO.dll`, with the Swift runtime
and FFTW linked in statically, and the control app with its Qt libraries
(`app\`). It stages a package in `dist\DSPMonitor-windows-<arch>` and also
zips it. The app builds only for the PC's own architecture.

**Install.** Copy the package to the target PC and double-click
`Install.cmd`. It asks for administrator rights, lists your playback devices,
and installs DSPMonitor on the one you pick. The installer:

- copies the APO to `C:\Program Files\DSPMonitor`, and the control app to
  its `app` folder with a Start menu entry;
- adds it after any effects the device already has;
- saves the device's previous settings;
- restarts Windows Audio.

| Command | Does |
|---|---|
| `Install.cmd -Device Speakers` | Installs on the named device without asking |
| `Install.cmd -List` | Only lists playback devices |
| `Check.cmd [path]` | Checks a config (see [Checking a config](#checking-a-config)) |
| `C:\Program Files\DSPMonitor\Uninstall.cmd` | Removes DSPMonitor and restores each device's previous effects |
| `Uninstall.cmd -Device Speakers` | Removes it from one device only |
| `Uninstall.cmd -RemoveConfig` | Also deletes the config and log |

The config is `%ProgramData%\DSPMonitor\config.json`, and errors are logged
to `%ProgramData%\DSPMonitor\DSPMonitorAPO.log`. The installer writes a
default config only if none exists, and lets signed-in users edit it without
administrator rights.

Each device it is installed on can have its own config instead:
`%ProgramData%\DSPMonitor\devices\{guid}.json`, named by the device's
endpoint GUID in lowercase (the installer prints the path, and the log names
each device as DSPMonitor starts on it). A device without one uses
`config.json`. Each device keeps its own faders (`devices\{guid}.faders.json`)
and its own [shared control block](#shared-control-block).

The audio engine runs as LOCAL SERVICE and cannot open files in your user
folder. Keep convolution files in `%ProgramData%\DSPMonitor\IRs`, where the
control app saves the ones it imports or generates.

The APO only sees shared-mode playback. Exclusive-mode streams bypass the
Windows audio engine and are not processed.

### Control app (Linux and Windows)

`gui/` holds a Qt 6 app for the Linux daemon and the Windows APO. It edits
the pipeline and writes it to the engine's `config.json`. It also shows
levels, spectrum, the engine's state and its log, and works the volume faders
through a [shared control block](#shared-control-block). A picker chooses the engine
to control: a device the APO runs on, or the default daemon or a named
instance, each with its own pipeline. On Linux it also picks the output device. The engine keeps running without the app; the
app never starts or stops it.

`make` and `make install` build and install it on Linux, and the Windows
package carries it. See [gui/README.md](gui/README.md) for details.

## Configuration

On Linux and Windows the pipeline is a JSON file. A minimal one:

```json
{
  "device": {
    "name": "USB DAC"
  },
  "filters": {},
  "mixers": {},
  "pipeline": []
}
```

- **`device`** names one output device. The audio system sets the chunk
  size on Linux and Windows: the engine processes each PipeWire cycle or APO
  call as it comes, whatever its length.
  - On Linux, `name` is matched against a sink's description (as shown in
    Sound Settings) or its `node.name`. Without a name, the filter follows the
    default sink and moves when the default changes.
  - On Windows the section is optional and only `follow_system_volume` is
    read. The APO is attached to devices by the installer.
  - **`follow_system_volume`** (default `false`) makes the main fader follow
    the device's own volume and mute (see [System volume](#system-volume)).
- **`filters`** and **`mixers`** define named processing blocks. Filters are
  `Gain`, `Volume`, `Loudness`, `Delay`, `Conv`, `Biquad` and `BiquadCombo`.
  Mixers route and sum channels and can change the channel count.
- **`pipeline`** is the ordered list of steps. Each step is a filter chain on
  some channels, or a mixer. The channel count must end where it started.

### Format comes from the device

Sample rate and channel count are not configured. They are read from the
device, and the engine follows the device when either one changes. There is
no sample-rate conversion.

- On Linux, the filter has the DAC's channel count and channel positions, and
  runs at the rate the PipeWire graph runs at. When the rate changes (for
  example, PipeWire switches to 44.1 kHz for a 44.1 kHz stream, or
  `clock.force-rate` is set), the pipeline is rebuilt for the new rate while
  the streams keep running. When the channel count changes (a new card
  profile, say), the streams are reopened.
- On Windows, the format is the one the audio engine negotiates with the APO.
- On macOS, it is the device's format, as set in Audio MIDI Setup or by the
  player. The app shows it but does not change it.

Because the format is only known at run time, these may contain the tokens
`$samplerate$` and `$channels$`:

- filter names;
- mixer names, and the step names that refer to them;
- `Conv` filenames.

The tokens are replaced with the device's values whenever the configuration
is built for a format. So `fir_$samplerate$` becomes `fir_44100`, and
`/path/to/filter_$samplerate$.raw` becomes `/path/to/filter_44100.raw`.
After a format change the configuration is resolved again and picks up the
files for the new rate.

### System volume

With `device.follow_system_volume` set (the "Main fader follows system
volume" switch in the apps' device settings), the main fader shows the
volume and mute of the output device as the system has them: the macOS
output device, the PipeWire sink, or the Windows endpoint. On a device whose
channels differ, it shows the loudest one. The link only reads: DSPMonitor
never sets the system volume, and the system applies it, so the main fader
passes the signal at unity while it is linked. Loudness compensation still
follows the real level.

While linked, the apps show the main fader but do not let it move; turn the
system volume instead. When the link ends (the option is turned off, or the
device stops), the main fader goes back to 0 dB, unmuted. A device with no
volume control of its own (some USB DACs on macOS) keeps the manual main
fader.

### Live reload

Save the file and the change applies at once. Filter, mixer and pipeline
changes swap in a new pipeline without interrupting playback, and running
filters keep their state.

- On Linux, `dspmonitor` watches the file with inotify, also through a symlink
  and however the editor saves. A `device` change reopens the streams.
- On Windows, the APO watches `config.json`.

A config that doesn't parse or validate is rejected, and the running pipeline
stays. On Linux the error goes to the journal; on Windows it goes to
`DSPMonitorAPO.log`. If the device disappears, the engine retries about once
a second and starts again when it comes back.

### Checking a config

`dspmonitor --check [path]` on Linux, or `Check.cmd [path]` on Windows, checks
a config without running it. Without a path, each uses the installed config.
It checks every rate given, in stereo by default. The rates default to
44.1, 48 and 96 kHz.

```bash
dspmonitor --check config.json --rates 48000,96000 --channels 6
```

```powershell
Check.cmd config.json -Rates 48000,96000 -Channels 6
```

It builds every filter, so it also catches biquads above Nyquist and missing
FIR files. It prints a line for each format. It exits with 0 if the config is
valid at every format, and with 1 if any format fails.

## GUI app features

### Stereo image
- **Stereo width**: from mono to extra-wide, or swapped channels.
- **Mid/side**: encode and decode mid/side signals.
- **Phase inversion**: flip the polarity of left, right or both channels.
- **Crossfeed**: 5 levels, for headphones.

### Equalization
- **Visual EQ editor**: an interactive frequency response graph with
  draggable band handles.
- **Presets**: import AutoEq and EqualizerAPO presets, or CSV files.
- **13 biquad types**: peaking, shelving, notch, pass filters and more.
- **Graphic EQ**: 2 to 64 bands, spread evenly in octaves over a frequency
  range you choose, each ±40 dB.
- **Convolution**: import impulse responses (WAV; raw 64/32-bit float or
  16/32-bit integer; text), one file per sample rate. The stage uses the file
  that matches the device rate, or the closest one.
- **Loudness compensation**: boosts bass and treble at low volume.
- **De-emphasis**: for CDs mastered with pre-emphasis.
- **DC protection**: a 7 Hz high-pass filter.

![Visual EQ editor in the Qt control app](docs/screenshots/windows-eq-editor.png)

### Editable chain
- **Stages**: add, remove, rename and reorder stages from the sidebar. A stage
  type can appear more than once.
- **Multichannel**: each stage picks the channels it acts on, and stereo
  stages pick their left/right pair. A matrix mixer stage can change the
  channel count. The end of the chain is fitted to the output device.
- **Split width**: widen or narrow only the band above a crossover.
- **Biquad Combo**: Butterworth and Linkwitz-Riley crossovers, a tilt EQ, or
  an N-point parametric EQ (a low shelf, any number of peaks, a high shelf).
- **Delay**: in ms, µs, s, samples or mm, with optional subsample precision.
- **Faders**: a main volume plus four aux faders. A Volume stage applies an
  aux fader to the channels you choose, for example to trim a subwoofer, with
  smooth ramps and a level limit. Loudness compensation can follow any fader.
  The main fader can instead follow the device's system volume.
- **Live editing**: slider moves update the running chain without a restart
  or a click.

### Room correction
- **Sweep measurement**: a logarithmic sine sweep, on any input and output
  device and channel, with a `.frd`/`.txt` microphone calibration file.
- **Averaging**: average measurements from several listening positions.
- **Plots**: magnitude, phase, impulse response, group delay and waterfall.
- **Target curves**: flat, B&K or Harman, shown with the measurement and the
  predicted result.
- **Auto PEQ**: fit peaking filters to the target, and save them as an EQ
  preset.
- **FIR correction**: design a correction filter for every standard rate
  from 32 kHz up, and save it as a convolution preset.
- **Subwoofer assist**: suggests a sub delay and crossover from mains-only
  and sub-only measurements.

### Monitoring
- **Meters and scopes**: peak/RMS meters, a VU meter, a spectrum analyser,
  a spectroscope and a vector scope.
- **Signal chain view**: the stages in order, and a graph of every channel,
  filter and mixer.
- **Mini player**: a compact floating window with volume, mute and levels,
  shown when the main window is minimized.

![Real-time FFT spectrum analyzer in the Qt control app](docs/screenshots/windows-spectrum.png)

![Dual analog VU meters on macOS](docs/screenshots/macos-vu-meter.png)

![Stereo vector scope on macOS](docs/screenshots/macos-vector-scope.png)

![Floating mini player on macOS](docs/screenshots/macos-mini-player.png)

## Development

```bash
make build          # build only (MODE=debug for a debug build)
make test           # run the test suite
make bench          # filter benchmarks in release mode
make clean          # remove build artifacts
make help           # list all targets
```

`make bench` builds the Rust comparison harness in `Tests/RustHarnesses`
first, so it needs `cargo`. On Windows, `build.ps1 -Test` runs the tests.

Local builds (`make`, `build.ps1`) are optimized for the build machine's CPU
(`-target-cpu native`, `-march=native`), so they may not run on an older
one. Builds on GitHub Actions, which are the published ones, are not;
`make NATIVE=0` does the same locally. The control app is built with one job
per hardware thread (`JOBS=n` to change).

`.github/workflows/ci.yml` builds and tests on macOS, Linux, Windows x64 and
Windows ARM64, and checks the example config. Every push to `main` also
publishes the macOS app and both Windows packages to the
[latest](https://github.com/Wang-Yue/CamillaDSP-Monitor/releases/tag/latest) release.

### FFT backend

The library's real FFT (`DSPFFT`) has a double-precision version,
`RealFFT<Double>`, used by convolution. It also has a single-precision
version, `RealFFT<Float>`, used by the spectrum analyzer. On Apple platforms
it uses vDSP from Accelerate. Elsewhere it uses [FFTW](https://www.fftw.org),
linking both `libfftw3` and `libfftw3f`. To build or test with FFTW on macOS
(`brew install fftw`), enable the `FFTW` package trait:

```bash
swift test --traits FFTW
```

FFTW is licensed under the GPL, so a binary built with FFTW is covered by the
GPL. This applies to the Linux and Windows builds. The default macOS build
does not link FFTW.

## Architecture

All three platforms share one engine, from config parsing to the `Pipeline`.
Only the code that moves audio in and out differs.

### Signal path (macOS)

```
 apps ──▶ output device ──▶ process tap (muted, excludes DSPMonitor)
                                   │
                                   ▼  private aggregate device
                        ┌──────────────────────┐   (tap + the output device)
  aggregate HAL IO      │ RenderEngine.render  │  tap channels, one cycle
  thread, one IOProc    │   ├ silence detector │  at a time
                        │   └ Pipeline.run     │  volume → filters → mixers
                        │          ▼           │
                        │  written straight    │  into the same cycle's
                        └──────────┬───────────┘  output buffers
                                   ▼
                             output device
```

1. **Capture.** `CoreAudioTap` creates a private process tap on the selected
   output device and wraps it in a private aggregate device. The tap mutes the
   device's original output and excludes DSPMonitor's own process, so only the
   processed signal is heard and playback is never captured again, even when
   capture and playback use the same device. The aggregate's main
   sub-device is the output device itself, so its one block-based IOProc
   gets the tapped input and the device's output buffers in the same call,
   on the HAL's real-time thread.
2. **Chunking.** The tap delivers interleaved `Float32`. The render engine
   converts the tapped channels straight into the pipeline's first
   working buffer, a planar `AudioChunk` of `Double` samples, and the
   pipeline processes it in place. Each cycle is processed as it comes, as
   on Linux. The aggregate
   is asked for IO buffers of `chunksize` frames, and the pipeline is built
   for that size (or for the size the device grants, if it refuses). The
   silence detector checks every cycle before it is processed.
3. **Processing.** `Pipeline.run` applies the master volume, then runs the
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
   one `RealFFT<Double>` forward and inverse transform per chunk. A call shorter
   than a segment is exact too: it is added to the block in progress, so the
   output never waits for a full segment. Its coefficients come
   inline, from one channel of a WAV file, or from a raw file (binary
   integer or float samples, or text). The channels of a step share one
   transformed impulse response.
4. **Playback.** The render engine writes each processed piece straight
   into the device's output buffers, in the same IOProc call that captured
   it, so there is no queue between capture and playback. The buffers are
   zeroed first: while the silence detector reports silence, when the
   render state is busy (the cycle is counted as skipped), or after a
   fault, the device outputs zeros.

   The engine adds no buffering. What remains is Core Audio's own round
   trip from a tap's input to the same call's output, about two IO buffers:
   measured at 48 kHz, 384 frames (8 ms) with 128-frame buffers and 1153
   frames (24 ms) with 512-frame ones.

There is no sample-rate conversion. The pipeline runs at the device's own
rate and channel count, read when the session opens. DSPMonitor never sets
the rate itself; when the device changes format, the engine rebuilds for the
new one (see *Session lifecycle and monitoring*).

### Linux and Windows

On Linux, the same `RenderEngine` runs between two PipeWire streams instead
of in one IOProc. The capture stream triggers the playback stream, and its
process callback dequeues the playback buffer and has the engine write
into it directly:

```
 apps ──▶ USB DAC (as chosen in Sound Settings)
             │  WirePlumber inserts the filter in front of the DAC
             ▼
   capture pw_stream (Audio/Sink, filter.smart)
             │  RenderEngine.render ──▶ Pipeline.run ──▶ playback buffer
             ▼
   playback pw_stream (passive, triggered by the capture side)
             │
             ▼
          USB DAC
```

There are no fixed chunks on Linux. PipeWire picks the cycle length (its
quantum, `clock.quantum` or `clock.force-quantum` in the settings metadata),
and the render engine processes each cycle as it arrives, so the playback
side gets it in the same cycle and the filter adds no latency. The pipeline
is built for the quantum seen when the session opens; when the quantum
changes later, the filters keep running (a convolution handles any call
length), and a cycle longer than the build size is processed in pieces.

On Windows, the audio engine calls the APO with interleaved `Float32`
buffers at a fixed format and processes them in place.
`APOProcessor` (in `DSPWindowsAPO`, free of COM so it is tested on every
platform) runs the pipeline on the audio engine's thread. It follows the
same real-time rules as below, and gets new pipelines through the same
`PipelineHandoff`. The two hosts share the rest of the control logic too:
`PipelineBuilder` builds every pipeline of a run (so rebuilds carry filter
state over), and `MainFaderLink` keeps the main fader on the system volume
(see [System volume](#system-volume)). What stays per host is who owns the
device and who drives the audio thread. The COM object is a small C shim (`CDSPMonitorAPO`) over
Swift exports in `DSPMonitorAPO`.

### Threads and ownership

| Context | Runs | Touches |
|---|---|---|
| Aggregate HAL IO thread | `RenderEngine.render`: the pipeline, written into the output buffers | render state (try-lock), atomics |
| `SwiftDSPEngine` actor | start/stop, config reload, 100 ms monitor | `EngineSession`, the control side of every mailbox |
| Main actor (app) | SwiftUI, `DSPEngineController`, `MonitoringController` | sends configurations through the `DSPEngine` actor facade; faders, state and signal go through an in-memory shared block (`ControlLink`) |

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
  Everything else is `Atomic`, including the telemetry's `AtomicBlock`
  cells and `ProcessingParameters`.
- **No ARC traffic in the inner loops.** Device buffers are reached through
  bounds-checked spans lent for one call. Pipeline steps are plain indices. Filters move
  their payload out with `consume` instead of copying it, so the per-sample
  loops make no retain/release calls.
- **No logging.** The IO threads only bump counters, such as skipped
  cycles. The control side reads and logs them.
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
- **System volume.** With `follow_system_volume`, the engine reads the
  device's volume in dB and its mute: Core Audio's per-channel volume in dB
  on macOS, the sink's `Props` on Linux (`volume` times the loudest of
  `channelVolumes`), and on Windows the APO's volume notifications
  (`IAudioProcessingObjectNotifications`, which Windows 11 offers only to an
  APO with `IAudioSystemEffects3`) plus one `IAudioEndpointVolume` read after
  `Initialize`. It writes that to the Main fader, and marks the fader as
  applied by the system: its ramp goes to unity while `currentVolume` still
  reports the system's level for Loudness. The engine never writes the
  system volume.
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

Telemetry through the engine API is off by default
(`DSPEngine.setTelemetryEnabled(_:)`); every app, the macOS one included,
reads the signal from the shared control block instead, which the engine
fills while an app watches (below). When it is on, after each chunk the IO thread stores per-channel RMS and peak levels
(before and after the pipeline) in atomics, and writes the samples into an
overwriting `HistoryRing`. Neither side waits or retries. The control side
snapshots the ring and computes the spectrum (a Hann-windowed FFT), the
scopes and the VU ballistics, away from the audio threads.

### Session lifecycle and monitoring

An `EngineSession` owns one run on one device format: the backend's
`AudioStream` (on macOS the tap's aggregate device and its IOProc; on Linux
the capture and playback streams) and the render engine. Where they are separate, playback starts
before capture, and capture stops before playback, so the producer never
feeds a stopped consumer.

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
  the app follows along. On macOS the device's rate, channels, liveness and
  volume are read from the HAL once and kept until one of its property
  listeners reports a change (which also asks for an early check), so the
  poll itself doesn't query the device.
- **Reconnect.** A disconnected device ends the session with a device
  error. While a configuration is wanted but no session runs (device gone,
  or a format the configuration can't handle), the engine retries about
  once a second, skipping a format it has already failed at.
- **Faults.** The first processing error from the IO thread ends the session.
- **Stall watchdog.** If the capture IO cycle counter doesn't advance for
  500 ms, the engine reports `stalled` until data flows again.
- **Retired pipelines.** Pipelines swapped out by the IO thread are freed.
- **Glitch counters.** Skipped cycles (played as silence because the
  render state was busy) are logged at most once a second.

The app polls `getStatus()` (at 10 Hz by default) for `running`, `paused`,
`stalled` or `inactive`, plus the stop reason.

Logging goes through `Logger` from the `DSPLogging` module, which sends each
record to a single process-wide handler. The app installs a handler that
buffers records and publishes them to the console view in batches at 10 Hz.

### Shared control block

Every control app talks to its engine through this block. The macOS app
runs its engine in process and gives it a block in plain memory
(`SharedState.inMemory()`); it reads it with `ControlLink`, the Swift
counterpart of the Qt app's `EngineLink`. The engine's side is
`ControlHost` (status, heartbeat, telemetry switch, saving faders), which the
Linux daemon runs too, and `MainFaderLink`.

On Linux and Windows a control app talks to each running engine through a
block of shared memory, one per engine instance (`dspm_block_name`): POSIX
shared memory `/dspmonitor-<uid>` from the default daemon and
`/dspmonitor-<uid>-<name>` from a named one, and on Windows the named file
mapping `Global\DSPMonitor-{guid}` for each device the APO runs on (which
signed-in users may read and write; `Global\DSPMonitor` if the APO cannot
tell its device). Its layout is the C struct in
`Sources/CDSPShared/include/DSPSharedState.h`, which the app compiles too.

- **Engine to app.** A heartbeat, the state, sample rate, channel count,
  chunk size, and the result of the last configuration load
  (`config_generation` counts loads; `config_status` and the message say
  whether it applied). Text fields carry the device, that message, the
  configuration file's path and, on Linux, the sinks a configuration may
  name (one `description<TAB>name` per line). Each has its own sequence
  lock.
- **App to engine.** The five faders. The app writes their levels and then
  bumps `fader_generation`. The audio thread applies the block's faders to
  `ProcessingParameters` every chunk, so the block is the source of truth.
  Once they have settled, the engine saves them next to the config
  (`faders.json`, or `<name>.faders.json` for a named instance or device),
  and a new block starts from that file. While `main_linked` is 1 the
  engine owns the main fader: it writes the system volume there and
  overrides the app's writes.
- **Log.** The engine also writes each log line to a ring of the latest
  256 (`log_count` counts them; each line has its own sequence stamp), and
  the app shows them in its console with its own, starting with the ones
  kept when it connects. The APO's lines go to every device's block, and a
  block opened later starts with the latest 64. The daemon still prints its
  log to stdout (the journal) and the APO to `DSPMonitorAPO.log`.
- **Telemetry.** While the app bumps `viewer_heartbeat` at least every
  500 ms, the audio thread publishes per-channel RMS and peak levels and the
  last 32768 frames of input and output in two rings. With no viewer it
  publishes nothing. On Windows only one stream per device (the first to
  claim it) publishes.

All fields are accessed atomically, and floats are stored as their bit
patterns. An app should map the block again when the heartbeat stops,
because a restarted engine creates a new one.

### Module layout

Each module lives in `Sources/<Module>`. Apps and the daemon import only
`DSPLib`, which re-exports the library modules and the platform backend.

| Module | Contents |
|---|---|
| `DSPConfig` | Configuration schema, validation, log levels |
| `DSPAudio` | `AudioChunk`, `AtomicBlock`, `ProcessingParameters`, `DSPOps` kernels |
| `DSPFFT` | `RealFFT<Float/Double>`, a real FFT with vDSP and FFTW backends |
| `DSPLogging` | `Logger` and the log handler |
| `DSPFilters` | Biquads and cascades, gain, volume, loudness, delay, convolution |
| `DSPMixer` | Channel routing and summing |
| `DSPPipeline` | Config parsing, the `Pipeline` graph and `PipelineBuilder` |
| `DSPBackend` | The `AudioBackend` protocol the engine drives |
| `DSPShared` | `SharedState`: the shared control block (layout and mapping in the C module `CDSPShared`); `MainFaderLink` |
| `DSPEngine` | `RenderEngine` (real-time core), `EngineSession`, `SwiftDSPEngine` |
| `DSPRoomCorrection` | Sweeps, deconvolution, target curves, FIR design and PEQ fitting |
| `DSPCoreAudio` | macOS backend: device queries, process tap, IOProcs, device watching |
| `DSPPipeWire` | Linux backend: the PipeWire filter WirePlumber places before the output device |
| `DSPWindowsAPO` | The Windows APO's processing, free of COM so it is tested everywhere |
| `DSPLib` | The `DSPEngine` actor API, re-exporting the modules above |
| `DSPMonitor` | The macOS SwiftUI app |
| `DSPMonitorDaemon` | The Linux daemon (`dspmonitor`) |
| `DSPMonitorAPO` | The Windows APO DLL; the COM ABI is in the C module `CDSPMonitorAPO` |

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
