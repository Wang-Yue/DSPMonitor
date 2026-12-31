<#
.SYNOPSIS
Installs DSPMonitor as an audio effect on one output device.

.DESCRIPTION
Copies DSPMonitor and its control app to Program Files, registers it with
Windows, and adds it to the chosen output device's effects, keeping any
effects already there. The app gets a Start menu entry.
Everything it changes is backed up for uninstall.ps1. Run it again to add
DSPMonitor to another device, or to update an installation.

The processing is configured by %ProgramData%\DSPMonitor\config.json,
which DSPMonitor rereads whenever it changes.

.PARAMETER Device
The output device: its number in the list this script shows, part of its
name (such as "USB"), or its endpoint ID. Without it, the script asks.

.PARAMETER List
Show the output devices and exit.

.EXAMPLE
.\install.ps1
.\install.ps1 -Device "USB DAC"
#>
[CmdletBinding()]
param(
  [string]$Device,
  [switch]$List,
  [switch]$Elevated
)

. (Join-Path $PSScriptRoot 'common.ps1')

# 0xAA64 (ARM64) or 0x8664 (x64), from the DLL's PE header.
function Get-MachineType([string]$Path) {
  $bytes = [IO.File]::ReadAllBytes($Path)
  $header = [BitConverter]::ToInt32($bytes, 0x3C)
  [BitConverter]::ToUInt16($bytes, $header + 4)
}

function Assert-Package {
  $dll = Join-Path $PSScriptRoot $DllName
  if (-not (Test-Path -LiteralPath $dll)) {
    throw "$DllName is missing next to this script. Run install.ps1 from the unpacked package."
  }
  $machine = Get-MachineType $dll
  $wanted = switch ($env:PROCESSOR_ARCHITECTURE) { 'ARM64' { 0xAA64 } 'AMD64' { 0x8664 } default { 0 } }
  if ($machine -ne $wanted) {
    $built = switch ($machine) { 0xAA64 { 'ARM64' } 0x8664 { 'x64' } default { 'another' } }
    throw "This package is for $built Windows, but this PC is $($env:PROCESSOR_ARCHITECTURE)."
  }
  foreach ($runtime in @('vcruntime140.dll', 'msvcp140.dll')) {
    if (-not (Test-Path -LiteralPath (Join-Path $env:SystemRoot "System32\$runtime"))) {
      $arch = if ($wanted -eq 0xAA64) { 'arm64' } else { 'x64' }
      throw ("The Microsoft Visual C++ runtime is not installed. Install it from " +
        "https://aka.ms/vs/17/release/vc_redist.$arch.exe and run this script again.")
    }
  }
  $dll
}

function Select-Endpoint([object[]]$Endpoints, [string]$Wanted) {
  if ($Wanted) {
    $index = 0
    if ([int]::TryParse($Wanted, [ref]$index) -and $index -ge 1 -and $index -le $Endpoints.Count) {
      return $Endpoints[$index - 1]
    }
    $found = @($Endpoints | Where-Object { $_.Id -eq $Wanted -or $_.Name -eq $Wanted })
    if ($found.Count -eq 0) {
      $found = @($Endpoints | Where-Object { $_.Name -like "*$Wanted*" })
    }
    if ($found.Count -eq 1) { return $found[0] }
    if ($found.Count -eq 0) { throw "No output device matches '$Wanted'." }
    throw "'$Wanted' matches several devices: $(($found | ForEach-Object Name) -join ', '). Be more specific."
  }
  while ($true) {
    $answer = Read-Host "Install on which device? (1-$($Endpoints.Count))"
    $index = 0
    if ([int]::TryParse($answer, [ref]$index) -and $index -ge 1 -and $index -le $Endpoints.Count) {
      return $Endpoints[$index - 1]
    }
  }
}

function Show-Endpoints([object[]]$Endpoints) {
  Write-Host 'Output devices:'
  for ($i = 0; $i -lt $Endpoints.Count; $i++) {
    $note = if ($Endpoints[$i].Installed) { '  [DSPMonitor installed]' } else { '' }
    Write-Host ("  {0}. {1}{2}" -f ($i + 1), $Endpoints[$i].Name, $note)
  }
}

function Install-Files([string]$Dll) {
  New-Item -ItemType Directory -Path $InstallDir -Force | Out-Null
  Copy-Item -LiteralPath $Dll -Destination $InstallDir -Force
  foreach ($script in @('common.ps1', 'uninstall.ps1', 'Uninstall.cmd', 'check.ps1', 'Check.cmd', 'README.txt')) {
    $source = Join-Path $PSScriptRoot $script
    if (Test-Path -LiteralPath $source) { Copy-Item -LiteralPath $source -Destination $InstallDir -Force }
  }
}

# The control app, if the package has it (build.ps1 -NoApp leaves it out).
function Install-App {
  $source = Join-Path $PSScriptRoot 'app'
  if (-not (Test-Path -LiteralPath (Join-Path $source 'DSPMonitor.exe'))) { return $false }
  Stop-App
  # Replace it whole, so no libraries of an older Qt stay behind.
  if (Test-Path -LiteralPath $AppDir) { Remove-Item -LiteralPath $AppDir -Recurse -Force }
  Copy-Item -LiteralPath $source -Destination $AppDir -Recurse -Force
  $shell = New-Object -ComObject WScript.Shell
  $shortcut = $shell.CreateShortcut($ShortcutPath)
  $shortcut.TargetPath = $AppExe
  $shortcut.WorkingDirectory = $AppDir
  $shortcut.Description = 'Configure and monitor DSPMonitor'
  $shortcut.Save()
  $true
}

function Register-APO {
  $dll = Join-Path $InstallDir $DllName
  Set-RegistryValue $ClassKey '' @{ Kind = 'String'; Data = 'DSPMonitor' } -Create
  Set-RegistryValue "$ClassKey\InprocServer32" '' @{ Kind = 'String'; Data = $dll } -Create
  Set-RegistryValue "$ClassKey\InprocServer32" 'ThreadingModel' @{ Kind = 'String'; Data = 'Both' } -Create

  # What APOObject.c reports from GetRegistrationProperties.
  $values = [ordered]@{
    FriendlyName = @{ Kind = 'String'; Data = 'DSPMonitor' }
    Copyright = @{ Kind = 'String'; Data = 'Copyright (c) 2026 Yue Wang' }
    MajorVersion = @{ Kind = 'DWord'; Data = 1 }
    MinorVersion = @{ Kind = 'DWord'; Data = 0 }
    Flags = @{ Kind = 'DWord'; Data = 0xF }
    MinInputConnections = @{ Kind = 'DWord'; Data = 1 }
    MaxInputConnections = @{ Kind = 'DWord'; Data = 1 }
    MinOutputConnections = @{ Kind = 'DWord'; Data = 1 }
    MaxOutputConnections = @{ Kind = 'DWord'; Data = 1 }
    MaxInstances = @{ Kind = 'DWord'; Data = [int32]-1 }
    NumAPOInterfaces = @{ Kind = 'DWord'; Data = 3 }
    APOInterface0 = @{ Kind = 'String'; Data = '{5FA00F27-ADD6-499a-8A9D-6B98521FA75B}' }  # IAudioSystemEffects
    APOInterface1 = @{ Kind = 'String'; Data = '{C58B31CD-FC6A-4255-BC1F-AD29BB0A4A17}' }  # IAudioSystemEffects3
    APOInterface2 = @{ Kind = 'String'; Data = '{56B0C76F-02FD-4B21-A52E-9F8219FC86E4}' }  # IAudioProcessingObjectNotifications
  }
  foreach ($entry in $values.GetEnumerator()) { Set-RegistryValue $APOKey $entry.Key $entry.Value -Create }
}

# Save the endpoint's effect values the first time DSPMonitor is added to
# it; a reinstall keeps the original backup.
function Backup-Endpoint([string]$EndpointId) {
  $backup = "$BackupKey\$EndpointId"
  if (Test-Path -LiteralPath $backup) { return }
  $fx = Get-FxKey $EndpointId
  # Marks the backup as taken even when the endpoint had none of the values.
  Set-RegistryValue $backup 'Endpoint' @{ Kind = 'String'; Data = $EndpointId } -Create
  foreach ($name in $FxValues) {
    $value = Get-RegistryValue $fx $name
    if ($value) { Set-RegistryValue $backup $name $value }
  }
}

function Add-Effect([string]$EndpointId) {
  $fx = Get-FxKey $EndpointId
  Remove-RegistryValue $fx $MisspelledEfx
  if (Test-CompositeEffects) {
    # Keep the device's own effects and run DSPMonitor after them. A legacy
    # single effect joins the list, since the list takes its place.
    $effects = @()
    $composite = Get-RegistryValue $fx $CompositeEfx
    $legacy = Get-RegistryValue $fx $LegacyEfx
    if ($composite) {
      $effects = @($composite.Data)
    } elseif ($legacy -and $legacy.Data -and $legacy.Data -ne $ClassId) {
      $effects = @($legacy.Data)
    }
    $effects = @($effects | Where-Object { $_ -and $_ -ne $ClassId }) + $ClassId
    if ($effects.Count -gt 1) {
      Write-Host "Keeping the device's own effects, DSPMonitor runs after: $(($effects | Select-Object -SkipLast 1) -join ', ')"
    }
    Set-RegistryValue $fx $CompositeEfx @{ Kind = 'MultiString'; Data = [string[]]$effects }
  } else {
    $legacy = Get-RegistryValue $fx $LegacyEfx
    if ($legacy -and $legacy.Data -ne $ClassId) {
      Write-Host "Replacing the device's own endpoint effect $($legacy.Data) (restored by uninstall)."
    }
    Set-RegistryValue $fx $LegacyEfx @{ Kind = 'String'; Data = $ClassId }
  }

  # The effect must run in the default processing mode.
  $modes = Get-RegistryValue $fx $EfxModes
  $list = if ($modes) { @($modes.Data) } else { @() }
  if (-not ($list -contains $DefaultMode)) {
    Set-RegistryValue $fx $EfxModes @{ Kind = 'MultiString'; Data = [string[]](@($list) + $DefaultMode) }
  }
}

function Initialize-DataDirectory {
  New-Item -ItemType Directory -Path $DataDir -Force | Out-Null
  # The audio engine runs as LOCAL SERVICE: it reads the config and writes the log.
  & icacls.exe $DataDir /grant '*S-1-5-19:(OI)(CI)M' /T /Q | Out-Null
  if ($LASTEXITCODE -ne 0) { throw "Cannot grant the audio service access to $DataDir." }
  if (-not (Test-Path -LiteralPath $ConfigPath)) {
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'config.json') -Destination $ConfigPath
    Write-Host "Created $ConfigPath (no processing yet)."
  }
  # Signed-in users may edit the config (the DSPMonitor app saves it in
  # place), without administrator rights.
  & icacls.exe $ConfigPath /grant '*S-1-5-4:M' /Q | Out-Null
  if ($LASTEXITCODE -ne 0) { throw "Cannot let signed-in users edit $ConfigPath." }
  # Each device's own config and faders ({endpoint guid}.json), which take
  # precedence over config.json; signed-in users may create and edit them.
  New-Item -ItemType Directory -Path $DevicesDir -Force | Out-Null
  & icacls.exe $DevicesDir /grant '*S-1-5-4:(OI)(CI)M' /Q | Out-Null
  if ($LASTEXITCODE -ne 0) { throw "Cannot let signed-in users edit $DevicesDir." }
  # The impulse responses the app saves; the audio engine cannot read them
  # from a user's profile.
  New-Item -ItemType Directory -Path $ImpulseResponsesDir -Force | Out-Null
  & icacls.exe $ImpulseResponsesDir /grant '*S-1-5-4:(OI)(CI)M' /Q | Out-Null
  if ($LASTEXITCODE -ne 0) { throw "Cannot let signed-in users edit $ImpulseResponsesDir." }
}

try {
  if (Invoke-Elevated $PSCommandPath $PSBoundParameters) { exit 0 }

  $endpoints = @(Get-RenderEndpoints | Where-Object Active | Sort-Object Name)
  if ($endpoints.Count -eq 0) { throw 'No active output devices found.' }
  if ($List) {
    Show-Endpoints $endpoints
    Wait-ForKey $Elevated
    exit 0
  }

  $dll = Assert-Package
  if (-not $Device) { Show-Endpoints $endpoints }
  $endpoint = Select-Endpoint $endpoints $Device
  Write-Host "Installing DSPMonitor on $($endpoint.Name)..."

  Stop-Audio
  try {
    Install-Files $dll
    $hasApp = Install-App
    Register-APO
    Backup-Endpoint $endpoint.Id
    Add-Effect $endpoint.Id
    Initialize-DataDirectory
  } finally {
    Start-Audio
  }

  Write-Host ''
  Write-Host "DSPMonitor is installed on $($endpoint.Name)."
  Write-Host "  Configuration: $ConfigPath (applied whenever it is saved)"
  Write-Host "  This device's: $(Join-Path $DevicesDir "$($endpoint.Id.ToLowerInvariant()).json") (used instead, if present)"
  Write-Host "  Log:           $LogPath"
  if ($hasApp) { Write-Host "  Control app:   DSPMonitor in the Start menu ($AppExe)" }
  Write-Host "  Check config:  $(Join-Path $InstallDir 'Check.cmd')"
  Write-Host "  Uninstall:     $(Join-Path $InstallDir 'Uninstall.cmd')"
  Wait-ForKey $Elevated
} catch {
  Write-Host ''
  Write-Host "Installation failed: $($_.Exception.Message)" -ForegroundColor Red
  Wait-ForKey $Elevated
  exit 1
}
