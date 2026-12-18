<#
.SYNOPSIS
Removes DSPMonitor from Windows.

.DESCRIPTION
Restores the effects of every output device DSPMonitor was installed on,
unregisters it, and deletes its program files, control app and Start menu
entry. The configuration and log
in %ProgramData%\DSPMonitor are kept unless -RemoveConfig is given.

.PARAMETER Device
Only remove DSPMonitor from this output device (number, part of its name,
or endpoint ID), and leave it installed elsewhere.

.PARAMETER RemoveConfig
Also delete %ProgramData%\DSPMonitor.
#>
[CmdletBinding()]
param(
  [string]$Device,
  [switch]$RemoveConfig,
  [switch]$Elevated
)

. (Join-Path $PSScriptRoot 'common.ps1')

function Restore-Endpoint([string]$EndpointId) {
  $fx = Get-FxKey $EndpointId
  $backup = "$BackupKey\$EndpointId"
  if (Test-Path -LiteralPath $backup) {
    foreach ($name in $FxValues) {
      $value = Get-RegistryValue $backup $name
      if ($value) { Set-RegistryValue $fx $name $value } else { Remove-RegistryValue $fx $name }
    }
    Remove-Item -LiteralPath $backup -Recurse -Force
    return
  }
  # No backup (installed by hand?): just take DSPMonitor out of the lists.
  $composite = Get-RegistryValue $fx $CompositeEfx
  if ($composite) {
    $rest = @(@($composite.Data) | Where-Object { $_ -ne $ClassId })
    if ($rest.Count -gt 0) {
      Set-RegistryValue $fx $CompositeEfx @{ Kind = 'MultiString'; Data = [string[]]$rest }
    } else {
      Remove-RegistryValue $fx $CompositeEfx
    }
  }
  $legacy = Get-RegistryValue $fx $LegacyEfx
  if ($legacy -and $legacy.Data -eq $ClassId) { Remove-RegistryValue $fx $LegacyEfx }
  Remove-RegistryValue $fx $MisspelledEfx
}

try {
  if (Invoke-Elevated $PSCommandPath $PSBoundParameters) { exit 0 }

  $endpoints = @(Get-RenderEndpoints | Where-Object { $_.Installed -or $_.HasBackup })
  if ($Device) {
    $index = 0
    $targets = if ([int]::TryParse($Device, [ref]$index) -and $index -ge 1 -and $index -le $endpoints.Count) {
      @($endpoints[$index - 1])
    } else {
      @($endpoints | Where-Object { $_.Id -eq $Device -or $_.Name -like "*$Device*" })
    }
    if ($targets.Count -ne 1) { throw "'$Device' does not name exactly one device DSPMonitor is installed on." }
  } else {
    $targets = $endpoints
  }

  Stop-Audio
  try {
    foreach ($endpoint in $targets) {
      Write-Host "Removing DSPMonitor from $($endpoint.Name)..."
      Restore-Endpoint $endpoint.Id
    }
    $remaining = @(Get-RenderEndpoints | Where-Object { $_.Installed -or $_.HasBackup })
    if ($remaining.Count -eq 0) {
      Write-Host 'Unregistering DSPMonitor...'
      foreach ($key in @($APOKey, $ClassKey, $StateKey)) {
        if (Test-Path -LiteralPath $key) { Remove-Item -LiteralPath $key -Recurse -Force }
      }
      Stop-App
      if (Test-Path -LiteralPath $ShortcutPath) { Remove-Item -LiteralPath $ShortcutPath -Force }
      if (Test-Path -LiteralPath $InstallDir) {
        # This script may be running from there; Windows deletes it after we exit.
        Get-ChildItem -LiteralPath $InstallDir | Where-Object { $_.FullName -ne $PSCommandPath -and $_.Name -ne 'common.ps1' } |
          Remove-Item -Recurse -Force
        $cleanup = "ping -n 3 127.0.0.1 >nul & rmdir /s /q `"$InstallDir`""
        Start-Process -FilePath 'cmd.exe' -ArgumentList '/c', $cleanup -WindowStyle Hidden
      }
      if ($RemoveConfig -and (Test-Path -LiteralPath $DataDir)) {
        Remove-Item -LiteralPath $DataDir -Recurse -Force
      }
    } else {
      Write-Host "Still installed on: $(($remaining | ForEach-Object Name) -join ', ')"
    }
  } finally {
    Start-Audio
  }

  Write-Host ''
  Write-Host 'Done.'
  if (-not $RemoveConfig -and (Test-Path -LiteralPath $DataDir)) {
    Write-Host "Your configuration is kept in $DataDir."
  }
  Wait-ForKey $Elevated
} catch {
  Write-Host ''
  Write-Host "Uninstall failed: $($_.Exception.Message)" -ForegroundColor Red
  Wait-ForKey $Elevated
  exit 1
}
