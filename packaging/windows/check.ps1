<#
.SYNOPSIS
Checks a DSPMonitor configuration file without applying it.

.DESCRIPTION
Runs the checks the APO makes before it applies a configuration, at each
of the given sample rates, and builds every filter (so FIR files that are
missing or unreadable are reported too). Uses the DSPMonitorAPO.dll next
to this script; audio is not affected. Exits with 0 if the configuration
is valid at every rate, 1 if not.

.PARAMETER Path
The file to check. Defaults to the one DSPMonitor uses.

.PARAMETER Rates
The sample rates to check at, separated by commas.

.PARAMETER Channels
The channel count to check with.

.EXAMPLE
.\check.ps1

.EXAMPLE
.\check.ps1 my-config.json -Rates 48000,96000 -Channels 6
#>
[CmdletBinding()]
param(
  [string]$Path = (Join-Path $env:ProgramData 'DSPMonitor\config.json'),
  # A string, not [int[]]: powershell -File (Check.cmd) passes "48000,96000" as one value.
  [string]$Rates = '44100,48000,96000',
  [ValidateRange(1, [int]::MaxValue)][int]$Channels = 2
)

Set-StrictMode -Version 3
$ErrorActionPreference = 'Stop'

$dll = Join-Path $PSScriptRoot 'DSPMonitorAPO.dll'
if (-not (Test-Path -LiteralPath $dll)) { throw "DSPMonitorAPO.dll is not next to this script ($PSScriptRoot)." }
$rateList = [int[]]@($Rates -split ',' | ForEach-Object {
  $rate = 0
  if (-not [int]::TryParse($_.Trim(), [ref]$rate) -or $rate -le 0) {
    throw "-Rates takes sample rates separated by commas, such as 44100,48000 (got '$Rates')."
  }
  $rate
})
# Relative to the current directory, as PowerShell users expect.
$Path = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)

Add-Type -TypeDefinition @"
using System.Runtime.InteropServices;
using System.Text;
public static class DSPMonitorCheck {
  [DllImport(@"$dll", CharSet = CharSet.Unicode, CallingConvention = CallingConvention.Cdecl)]
  public static extern int dspmonitor_check_config(
    string path, int[] rates, int rateCount, int channels, StringBuilder report, int capacity);
}
"@

$report = New-Object System.Text.StringBuilder 65536
$result = [DSPMonitorCheck]::dspmonitor_check_config($Path, $rateList, $rateList.Count, $Channels, $report, $report.Capacity)
if ($result -lt 0) { throw 'The check was called with bad arguments.' }
Write-Host $Path
Write-Host $report.ToString()
exit $result
