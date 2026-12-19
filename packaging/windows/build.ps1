<#
.SYNOPSIS
Builds the DSPMonitor APO and packages it for installation.

.DESCRIPTION
Finds Swift and vcpkg, installs FFTW through vcpkg if it is missing,
builds DSPMonitorAPO.dll (one self-contained DLL: Swift runtime and FFTW
linked in) and the control app (gui\, with its Qt libraries in app\), and
writes dist\DSPMonitor-windows-<arch>\ and a .zip of it. Copy the folder or
zip to any PC and run Install.cmd there.

Outside GitHub Actions the DLL is optimized for this PC's CPU, so the
package may not run on an older one; GitHub Actions and cross-builds stay
portable.

The app needs Qt 6 for the target architecture (Core, Widgets, Network,
Concurrent and Multimedia), CMake and the Visual Studio C++ tools. Qt is
looked for in -QtDir, QT_ROOT_DIR, Qt6_DIR and C:\Qt\<version>\msvc*.

vcpkg is looked for in VCPKG_ROOT, on PATH, and in %USERPROFILE%\vcpkg;
without one, a private copy is set up in .build\vcpkg (needs git).

.PARAMETER Arch
The Windows to build for: arm64 or x64. Defaults to this PC's Swift
target; the other one is cross-compiled (the toolchain ships both SDKs).

.PARAMETER Test
Also run the Swift test suite (only for this PC's own architecture).

.PARAMETER QtDir
The Qt installation to build the app with, such as C:\Qt\6.8.3\msvc2022_64.

.PARAMETER NoApp
Leave the control app out of the package (no Qt needed).

.EXAMPLE
.\packaging\windows\build.ps1

.EXAMPLE
.\packaging\windows\build.ps1 -Arch x64 -NoApp
#>
[CmdletBinding()]
param(
  [ValidateSet('arm64', 'x64')][string]$Arch,
  [switch]$Test,
  [string]$QtDir,
  [switch]$NoApp
)

Set-StrictMode -Version 3
$ErrorActionPreference = 'Stop'

$repository = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)

function Invoke-Checked([string]$What, [scriptblock]$Command) {
  & $Command
  if ($LASTEXITCODE -ne 0) { throw "$What failed (exit code $LASTEXITCODE)." }
}

function Find-Vcpkg {
  $candidates = @()
  if ($env:VCPKG_ROOT) { $candidates += $env:VCPKG_ROOT }
  $onPath = Get-Command vcpkg.exe -ErrorAction SilentlyContinue
  if ($onPath) { $candidates += (Split-Path -Parent $onPath.Source) }
  $candidates += (Join-Path $env:USERPROFILE 'vcpkg')
  $candidates += (Join-Path $repository '.build\vcpkg')
  foreach ($root in $candidates) {
    if (Test-Path -LiteralPath (Join-Path $root 'vcpkg.exe')) { return $root }
  }

  $root = Join-Path $repository '.build\vcpkg'
  if (-not (Get-Command git.exe -ErrorAction SilentlyContinue)) {
    throw 'vcpkg was not found and git is not installed to fetch it. Install vcpkg (https://vcpkg.io) or set VCPKG_ROOT.'
  }
  Write-Host "vcpkg not found; setting it up in $root..."
  Invoke-Checked 'Cloning vcpkg' { git clone --depth 1 https://github.com/microsoft/vcpkg.git $root }
  Invoke-Checked 'Bootstrapping vcpkg' { & (Join-Path $root 'bootstrap-vcpkg.bat') -disableMetrics }
  $root
}

# A Qt installation for `$Arch` (the folder with bin\windeployqt.exe).
function Find-Qt([string]$Arch) {
  $suffix = if ($Arch -eq 'arm64') { '_arm64' } else { '_64' }
  $candidates = @()
  if ($QtDir) { $candidates += $QtDir }
  if ($env:QT_ROOT_DIR) { $candidates += $env:QT_ROOT_DIR }
  # Qt6_DIR points at lib\cmake\Qt6.
  if ($env:Qt6_DIR) { $candidates += (Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $env:Qt6_DIR))) }
  if (Test-Path -LiteralPath 'C:\Qt') {
    $candidates += @(Get-ChildItem -Path 'C:\Qt\*\msvc*' -Directory -ErrorAction SilentlyContinue |
      Where-Object { $_.Name.EndsWith($suffix) } |
      Sort-Object { try { [version]$_.Parent.Name } catch { [version]'0.0' } } -Descending |
      ForEach-Object FullName)
  }
  foreach ($root in $candidates) {
    if (Test-Path -LiteralPath (Join-Path $root 'bin\windeployqt.exe')) { return $root }
  }
  if ($QtDir) { throw "$QtDir is not a Qt installation (no bin\windeployqt.exe)." }
  throw ("Qt 6 for $Arch was not found, so the control app cannot be built. Install it " +
    "(https://www.qt.io/download-qt-installer, with Qt Multimedia), pass -QtDir, or pass -NoApp to leave the app out.")
}

# CMake on PATH, or the one that comes with Visual Studio.
function Find-CMake {
  $onPath = Get-Command cmake.exe -ErrorAction SilentlyContinue
  if ($onPath) { return $onPath.Source }
  $vswhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\vswhere.exe'
  if (Test-Path -LiteralPath $vswhere) {
    $vs = & $vswhere -latest -products * -property installationPath
    if ($vs) {
      $bundled = Join-Path $vs 'Common7\IDE\CommonExtensions\Microsoft\CMake\CMake\bin\cmake.exe'
      if (Test-Path -LiteralPath $bundled) { return $bundled }
    }
  }
  throw 'CMake was not found. Install it (or the C++ CMake tools in Visual Studio), or pass -NoApp.'
}

# Build the control app into `$Destination` with the Qt libraries it needs.
function Build-App([string]$Arch, [string]$Destination) {
  $qt = Find-Qt $Arch
  $cmake = Find-CMake
  $build = Join-Path $repository ".build\app-$Arch"
  $platform = if ($Arch -eq 'arm64') { 'ARM64' } else { 'x64' }
  Write-Host "Building the control app for $Arch with Qt from $qt..."
  # The Visual Studio generator finds the compiler without a developer prompt.
  $nativeArch = if ($native) { 'ON' } else { 'OFF' }
  Invoke-Checked 'Configuring the app' {
    & $cmake -S (Join-Path $repository 'gui') -B $build -A $platform "-DCMAKE_PREFIX_PATH=$qt" "-DNATIVE_ARCH=$nativeArch"
  }
  Invoke-Checked 'Building the app' {
    & $cmake --build $build --config Release --parallel ([Environment]::ProcessorCount)
  }
  New-Item -ItemType Directory -Path $Destination -Force | Out-Null
  Copy-Item -LiteralPath (Join-Path $build 'Release\DSPMonitor.exe') -Destination $Destination
  # The C++ runtime is installed system-wide, as the APO needs it too.
  Invoke-Checked 'windeployqt' {
    & (Join-Path $qt 'bin\windeployqt.exe') --release --no-translations --no-compiler-runtime `
      --no-system-d3d-compiler --no-opengl-sw (Join-Path $Destination 'DSPMonitor.exe')
  }
}

if (-not (Get-Command swift.exe -ErrorAction SilentlyContinue)) {
  throw 'Swift was not found. Install it from https://www.swift.org/install/windows/ and open a new terminal.'
}

$hostTriple = (& swift.exe -print-target-info | ConvertFrom-Json).target.triple
$hostArch = switch -Wildcard ($hostTriple) {
  'aarch64-*' { 'arm64' }
  'x86_64-*' { 'x64' }
  default { throw "Unsupported Swift target $hostTriple." }
}
$arch = if ($Arch) { $Arch } else { $hostArch }
if ($Test -and $arch -ne $hostArch) {
  throw "Tests run only for this PC's architecture ($hostArch), not $arch."
}
# Cross-building a Qt app needs a second, host Qt for its tools.
if (-not $NoApp -and $arch -ne $hostArch) {
  throw "The control app builds only for this PC's architecture ($hostArch). Pass -NoApp to package $arch without it."
}
# Fail before the long Swift build, not after it.
if (-not $NoApp) {
  $null = Find-Qt $arch
  $null = Find-CMake
}
# Local builds are tuned for this PC's CPU; GitHub Actions builds, which
# are published, and cross-builds stay portable.
$native = ($env:GITHUB_ACTIONS -ne 'true') -and ($arch -eq $hostArch)
$targetFlags = @()
if ($native) {
  $targetFlags = @('-Xswiftc', '-target-cpu', '-Xswiftc', 'native', '-Xcc', '-march=native')
}
if ($arch -ne $hostArch) {
  $cpu = if ($arch -eq 'arm64') { 'aarch64' } else { 'x86_64' }
  $targetFlags = @('--arch', $cpu)
}

# Static FFTW against the shared C runtime, as Swift links: the APO must be
# one DLL, since the audio engine will not find libraries next to it.
$triplet = "$arch-windows-static-md"
$vcpkg = Find-Vcpkg
$fftw = Join-Path $vcpkg "installed\$triplet"
if (-not (Test-Path -LiteralPath (Join-Path $fftw 'lib\fftw3f.lib'))) {
  Write-Host "Installing FFTW ($triplet) with vcpkg; this takes a few minutes the first time..."
  Invoke-Checked 'Installing FFTW' { & (Join-Path $vcpkg 'vcpkg.exe') install "fftw3:$triplet" }
}

$swiftFlags = @('-c', 'release', '--static-swift-stdlib') + $targetFlags + @(
  '-Xcc', "-I$fftw\include", '-Xlinker', "/LIBPATH:$fftw\lib")

Push-Location $repository
try {
  Write-Host "Building DSPMonitorAPO.dll for $arch..."
  Invoke-Checked 'swift build' { swift build @swiftFlags --product DSPMonitorAPO }
  if ($Test) {
    Write-Host 'Running tests...'
    Invoke-Checked 'swift test' { swift test @targetFlags -Xcc "-I$fftw\include" -Xlinker "/LIBPATH:$fftw\lib" }
  }
  $binPath = (& swift build @swiftFlags --show-bin-path).Trim()
} finally {
  Pop-Location
}

$name = "DSPMonitor-windows-$arch"
$dist = Join-Path $repository 'dist'
$package = Join-Path $dist $name
if (Test-Path -LiteralPath $package) { Remove-Item -LiteralPath $package -Recurse -Force }
New-Item -ItemType Directory -Path $package -Force | Out-Null

Copy-Item -LiteralPath (Join-Path $binPath 'DSPMonitorAPO.dll') -Destination $package
foreach ($file in @('install.ps1', 'uninstall.ps1', 'common.ps1', 'check.ps1', 'Install.cmd', 'Uninstall.cmd', 'Check.cmd', 'README.txt')) {
  Copy-Item -LiteralPath (Join-Path $PSScriptRoot $file) -Destination $package
}
Copy-Item -LiteralPath (Join-Path $repository 'packaging\config.json') -Destination $package
if (-not $NoApp) { Build-App $arch (Join-Path $package 'app') }

$zip = Join-Path $dist "$name.zip"
if (Test-Path -LiteralPath $zip) { Remove-Item -LiteralPath $zip -Force }
Compress-Archive -Path (Join-Path $package '*') -DestinationPath $zip

Write-Host ''
Write-Host "Package: $package"
Write-Host "Zip:     $zip"
Write-Host 'To install, run Install.cmd from the package (it asks for administrator rights).'
