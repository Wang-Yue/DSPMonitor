<#
.SYNOPSIS
Builds the DSPMonitor APO and packages it for installation.

.DESCRIPTION
Finds Swift and vcpkg, installs FFTW through vcpkg if it is missing,
builds DSPMonitorAPO.dll (one self-contained DLL: Swift runtime and FFTW
linked in), and writes dist\DSPMonitor-windows-<arch>\ and a .zip of it.
Copy the folder or zip to any PC and run Install.cmd there.

vcpkg is looked for in VCPKG_ROOT, on PATH, and in %USERPROFILE%\vcpkg;
without one, a private copy is set up in .build\vcpkg (needs git).

.PARAMETER Arch
The Windows to build for: arm64 or x64. Defaults to this PC's Swift
target; the other one is cross-compiled (the toolchain ships both SDKs).

.PARAMETER Test
Also run the Swift test suite (only for this PC's own architecture).

.EXAMPLE
.\packaging\windows\build.ps1

.EXAMPLE
.\packaging\windows\build.ps1 -Arch x64
#>
[CmdletBinding()]
param(
  [ValidateSet('arm64', 'x64')][string]$Arch,
  [switch]$Test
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
$targetFlags = @()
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
    Invoke-Checked 'swift test' { swift test -Xcc "-I$fftw\include" -Xlinker "/LIBPATH:$fftw\lib" }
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

$zip = Join-Path $dist "$name.zip"
if (Test-Path -LiteralPath $zip) { Remove-Item -LiteralPath $zip -Force }
Compress-Archive -Path (Join-Path $package '*') -DestinationPath $zip

Write-Host ''
Write-Host "Package: $package"
Write-Host "Zip:     $zip"
Write-Host 'To install, run Install.cmd from the package (it asks for administrator rights).'
