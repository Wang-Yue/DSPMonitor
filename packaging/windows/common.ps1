# Shared by install.ps1 and uninstall.ps1: names, registry locations, and
# helpers for render endpoints and the Windows audio service.
#
# Endpoint effects are configured per render endpoint under
#   HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\MMDevices\Audio\Render\{id}\FxProperties
# with property keys from the Windows SDK:
#   PKEY_FX_EndpointEffectClsid            {d04e05a6-...},7   one CLSID (before Windows 10 1803)
#   PKEY_CompositeFX_EndpointEffectClsid   {d04e05a6-...},15  a list (Windows 10 1803 and later)
#   PKEY_EFX_ProcessingModes_Supported_For_Streaming  {d3993a3f-...},7

Set-StrictMode -Version 3
$ErrorActionPreference = 'Stop'

# Must match kClassID in Sources/CDSPMonitorAPO/APOObject.c.
$ClassId = '{4E8D9F72-3985-4F5C-A811-5D2D4B937061}'
$DllName = 'DSPMonitorAPO.dll'
$InstallDir = Join-Path $env:ProgramFiles 'DSPMonitor'
$DataDir = Join-Path $env:ProgramData 'DSPMonitor'
$ConfigPath = Join-Path $DataDir 'config.json'
$DevicesDir = Join-Path $DataDir 'devices'
$ImpulseResponsesDir = Join-Path $DataDir 'IRs'
$LogPath = Join-Path $DataDir 'DSPMonitorAPO.log'
# The control app (DSPMonitor.exe and its Qt libraries), and its Start menu entry.
$AppDir = Join-Path $InstallDir 'app'
$AppExe = Join-Path $AppDir 'DSPMonitor.exe'
$ShortcutPath = Join-Path $env:ProgramData 'Microsoft\Windows\Start Menu\Programs\DSPMonitor.lnk'

$StateKey = 'HKLM:\SOFTWARE\DSPMonitor'
$BackupKey = "$StateKey\EndpointBackups"
$RenderKey = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\MMDevices\Audio\Render'
$ClassKey = "HKLM:\SOFTWARE\Classes\CLSID\$ClassId"
$APOKey = "HKLM:\SOFTWARE\Classes\AudioEngine\AudioProcessingObjects\$ClassId"

$CompositeEfx = '{d04e05a6-594b-4fb6-a80d-01af5eed7d1d},15'
$LegacyEfx = '{d04e05a6-594b-4fb6-a80d-01af5eed7d1d},7'
$EfxModes = '{d3993a3f-99c2-4402-b5ec-a92a0367664b},7'
# An earlier installer wrote this misspelled key; it is removed on sight.
$MisspelledEfx = '{D04E05A6-594B-4FB6-A80D-01AF5EEDD7D1},7'
$DefaultMode = '{C18E2F7E-933D-4965-B7D1-1EEF228D2AF3}'
# Every FxProperties value the installer may change, and so backs up.
$FxValues = @($CompositeEfx, $LegacyEfx, $EfxModes, $MisspelledEfx)

$NameProperty = '{a45c254e-df1c-4efd-8020-67d146a850e0},2'       # "Speakers"
$InterfaceProperty = '{b3f8fa53-0004-438e-9003-51a46e139bfc},6'  # "USB DAC"

function Test-Administrator {
  $principal = New-Object Security.Principal.WindowsPrincipal(
    [Security.Principal.WindowsIdentity]::GetCurrent())
  $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

# Relaunch `$Script` elevated with the same parameters, plus -Elevated so
# its new window waits for a key press before closing. Returns $true if it
# relaunched, in which case the caller should exit.
function Invoke-Elevated([string]$Script, [hashtable]$Parameters) {
  if (Test-Administrator) { return $false }
  $arguments = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$Script`"", '-Elevated')
  foreach ($entry in $Parameters.GetEnumerator()) {
    if ($entry.Value -is [switch]) {
      if ($entry.Value.IsPresent) { $arguments += "-$($entry.Key)" }
    } else {
      $arguments += "-$($entry.Key)"
      $arguments += "`"$($entry.Value)`""
    }
  }
  Write-Host 'Administrator rights are needed; asking Windows for them...'
  try {
    Start-Process -FilePath 'powershell.exe' -Verb RunAs -ArgumentList $arguments | Out-Null
  } catch {
    throw 'Administrator rights were not granted.'
  }
  $true
}

# Registry access goes through .NET rather than the registry provider:
# endpoint keys grant administrators only SetValue and ReadKey, and the
# provider's cmdlets ask for full write access to change a value.
function Open-MachineKey([string]$Key, [bool]$Write, [bool]$Create = $false) {
  $path = $Key -replace '^HKLM:\\', ''
  $machine = [Microsoft.Win32.Registry]::LocalMachine
  if ($Create) { return $machine.CreateSubKey($path) }
  $rights = [Security.AccessControl.RegistryRights]::ReadKey
  $check = [Microsoft.Win32.RegistryKeyPermissionCheck]::ReadSubTree
  if ($Write) {
    $rights = $rights -bor [Security.AccessControl.RegistryRights]::SetValue
    $check = [Microsoft.Win32.RegistryKeyPermissionCheck]::ReadWriteSubTree
  }
  $machine.OpenSubKey($path, $check, $rights)
}

# The value `$Name` under `$Key` as @{ Kind; Data }, or $null if absent.
function Get-RegistryValue([string]$Key, [string]$Name) {
  $handle = Open-MachineKey $Key $false
  if (-not $handle) { return $null }
  try {
    if (-not ($handle.GetValueNames() -contains $Name)) { return $null }
    @{
      Kind = $handle.GetValueKind($Name)
      Data = $handle.GetValue($Name, $null, 'DoNotExpandEnvironmentNames')
    }
  } finally {
    $handle.Close()
  }
}

# Set a value, creating `$Key` if needed (`-Create`; not for endpoint keys,
# which always exist and cannot be created by administrators).
function Set-RegistryValue([string]$Key, [string]$Name, [hashtable]$Value, [switch]$Create) {
  $handle = Open-MachineKey $Key $true $Create.IsPresent
  if (-not $handle) { throw "Registry key $Key does not exist." }
  try {
    $handle.SetValue($Name, $Value.Data, [Microsoft.Win32.RegistryValueKind]$Value.Kind)
  } finally {
    $handle.Close()
  }
}

function Remove-RegistryValue([string]$Key, [string]$Name) {
  if (-not (Get-RegistryValue $Key $Name)) { return }
  $handle = Open-MachineKey $Key $true
  try { $handle.DeleteValue($Name, $false) } finally { $handle.Close() }
}

function Get-FxKey([string]$EndpointId) { "$RenderKey\$EndpointId\FxProperties" }

function Test-EndpointHasDSPMonitor([string]$EndpointId) {
  $key = Get-FxKey $EndpointId
  foreach ($name in @($CompositeEfx, $LegacyEfx)) {
    $value = Get-RegistryValue $key $name
    if ($value -and (@($value.Data) -contains $ClassId)) { return $true }
  }
  $false
}

function Get-RenderEndpoints {
  foreach ($key in Get-ChildItem -LiteralPath $RenderKey) {
    $id = $key.PSChildName
    $state = Get-RegistryValue "$RenderKey\$id" 'DeviceState'
    $propertiesKey = "$RenderKey\$id\Properties"
    $name = (Get-RegistryValue $propertiesKey $NameProperty)
    $interface = (Get-RegistryValue $propertiesKey $InterfaceProperty)
    $display = if ($name) { $name.Data } else { 'Unnamed output' }
    if ($interface) { $display = "$display ($($interface.Data))" }
    [pscustomobject]@{
      Id = $id
      Name = $display
      Active = ($state -and $state.Data -eq 1)
      Installed = (Test-EndpointHasDSPMonitor $id)
      HasBackup = (Test-Path -LiteralPath "$BackupKey\$id")
    }
  }
}

# Windows 10 1803 (build 17134) introduced lists of endpoint effects.
function Test-CompositeEffects { [Environment]::OSVersion.Version.Build -ge 17134 }

function Stop-Audio {
  Write-Host 'Stopping Windows Audio...'
  Stop-Service -Name Audiosrv -Force
  # The audio engine process holds the APO DLL open; wait until it exits.
  $deadline = (Get-Date).AddSeconds(10)
  while ((Get-Process -Name audiodg -ErrorAction SilentlyContinue) -and (Get-Date) -lt $deadline) {
    Start-Sleep -Milliseconds 200
  }
}

function Start-Audio {
  Write-Host 'Starting Windows Audio...'
  Start-Service -Name AudioEndpointBuilder
  Start-Service -Name Audiosrv
}

# Close the control app if it runs from the installation, so its files can
# be replaced or removed.
function Stop-App {
  $running = @(Get-Process -Name DSPMonitor -ErrorAction SilentlyContinue |
    Where-Object { $_.Path -and $_.Path.StartsWith($AppDir, [StringComparison]::OrdinalIgnoreCase) })
  if ($running.Count -eq 0) { return }
  Write-Host 'Closing the DSPMonitor app...'
  $running | Stop-Process -Force
  $running | Wait-Process -Timeout 10 -ErrorAction SilentlyContinue
}

function Wait-ForKey([bool]$Elevated) {
  if ($Elevated) {
    Write-Host ''
    Read-Host 'Press Enter to close this window' | Out-Null
  }
}
