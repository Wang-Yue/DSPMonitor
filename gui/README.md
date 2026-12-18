# DSPMonitor for Linux and Windows

A Qt 6 desktop app for the DSPMonitor engine on Linux and Windows: build the
processing pipeline, move the faders and watch the signal, much as the macOS
app does.

## How it talks to the engine

The engine (the `dspmonitor` service on Linux, the APO on Windows) runs on its
own; this app never starts or stops it.

- **Configuration.** The app writes the engine's `config.json`, and the engine
  reloads it by itself. The app keeps its own pipeline (stages, EQ and
  convolution presets) and generates the configuration from it. If the file
  was changed by something other than this app, it is copied to
  `config.json.bak` before the first overwrite.
- **Live control and telemetry.** Faders, status, format, levels and recent
  samples (for the meters, spectrum, spectrogram and vector scope) pass
  through the engine's shared control block (`Sources/CDSPShared`). The
  engine saves the faders and restores them when it restarts, so on connect
  the app takes their levels from the engine.
- **One engine per device.** The picker at the top of the device view chooses
  which engine the app controls: on Windows each device the APO is installed
  on, on Linux the default daemon and each named instance
  (`dspmonitor@<name>`). Every engine keeps its own pipeline, bypass, chunk
  size and output device in the app, and its own configuration file. On
  Windows, editing a device that still runs the shared `config.json` gives it
  its own file, so the other devices keep theirs.
- **Bypass** (Space, or the toolbar button) writes a configuration without a
  pipeline. Audio then passes through unchanged and your pipeline stays put.

| | Linux | Windows |
| :--- | :--- | :--- |
| Engine | `systemctl --user start dspmonitor`, or `dspmonitor@<name>` for another sink | Starts with the first sound on an installed device |
| Picker | The default daemon and each named instance | Each device `Install.cmd` installed it on |
| Configuration | `~/.config/dspmonitor/config.json`; `devices/<name>.json` for a named instance | `%ProgramData%\DSPMonitor\devices\{guid}.json`, else `config.json` |
| Device | Choose the instance's sink, or follow the default | The picked device |
| Chunk size | Selectable | Set by the audio system |

## Pipeline stages

Balance, Width, M/S Proc, Phase Invert, Crossfeed, Split Width, EQ (with
AutoEQ and oratory1990 presets, and room correction), Loudness, Emphasis,
DC Protection, Gain, Volume, Delay, Biquad Combo (including the graphic EQ),
Convolution and the Matrix Mixer.

## Building

You need CMake 3.20 or later, a C++17 compiler and Qt 6 (Core, Widgets,
Network, Concurrent and Multimedia).

```bash
# Debian / Ubuntu
sudo apt install cmake g++ qt6-base-dev qt6-multimedia-dev

cmake -S gui -B .build/gui -DCMAKE_BUILD_TYPE=Release
cmake --build .build/gui -j
sudo cmake --install .build/gui     # Linux: binary, .desktop entry and icon
```

On Windows, point CMake at your Qt installation, for example with
`-DCMAKE_PREFIX_PATH=C:\Qt\6.8.0\msvc2022_64`, and run `windeployqt` on the
built `DSPMonitor.exe`. On macOS the app builds for development only; there
the SwiftUI app is the one to use.
