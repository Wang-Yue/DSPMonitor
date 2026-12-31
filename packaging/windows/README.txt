DSPMonitor for Windows
======================

DSPMonitor runs as an audio effect on one output device (speakers, a USB
DAC, ...): everything Windows plays on that device in shared mode passes
through it.

Install
-------
Double-click Install.cmd, allow administrator rights, and pick the device
from the list. Or, from PowerShell:

    .\install.ps1 -Device "USB DAC"     (a number, part of the name, or an ID)
    .\install.ps1 -List                 (show the devices)

The installer keeps any effects the device already has (DSPMonitor runs
after them) and backs up everything it changes. Run it again to add
DSPMonitor to another device or to update it. Windows Audio restarts
during installation, so sound stops for a moment.

The DSPMonitor control app is installed too: open DSPMonitor from the
Start menu to build the pipeline, move the faders and watch the levels.

Configure
---------
Edit C:\ProgramData\DSPMonitor\config.json. DSPMonitor applies it as soon
as it is saved; there is nothing to restart. To give one device its own
configuration, save it as C:\ProgramData\DSPMonitor\devices\{guid}.json,
with the device's endpoint GUID in lowercase (the installer prints the
path, and the log names each device DSPMonitor starts on); that device then
uses it instead of config.json. Each device also keeps its own volume
faders, in devices\{guid}.faders.json. The DSPMonitor app does this for
you: pick the device and edit its pipeline. Convolution files must be
readable by the audio engine (the LOCAL SERVICE account), which cannot open
files in your user folder: keep them in C:\ProgramData\DSPMonitor\IRs, as
the app does. No "device" section is
needed: Windows decides the sample rate, channel count and block size, and
DSPMonitor follows. (Configurations with the old "devices" section are
rejected; the log says what to change.) If the file is missing or
invalid, audio passes through unchanged (and the running configuration is
kept when an edit is invalid); the reason is in
C:\ProgramData\DSPMonitor\DSPMonitorAPO.log.

To check a configuration without applying it, run Check.cmd (also copied
to C:\Program Files\DSPMonitor). It tries the file at 44.1, 48 and 96 kHz
in stereo, building every filter, and lists what is wrong at each rate:

    .\check.ps1                                   (the file DSPMonitor uses)
    .\check.ps1 my-config.json -Rates 48000,96000 -Channels 6

Uninstall
---------
Run Uninstall.cmd (also copied to C:\Program Files\DSPMonitor). It restores
the devices' original effects and removes the app. Add -RemoveConfig to
uninstall.ps1 to delete C:\ProgramData\DSPMonitor too, or -Device "..." to
remove DSPMonitor from one device only.

Notes
-----
* Exclusive-mode applications bypass the Windows audio engine, and so
  DSPMonitor.
* Requires the Microsoft Visual C++ runtime (the installer says if it is
  missing).
