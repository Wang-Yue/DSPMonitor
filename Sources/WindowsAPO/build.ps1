$ErrorActionPreference = 'Stop'

$repository = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
$vcpkg = Join-Path $env:USERPROFILE 'vcpkg\installed\arm64-windows'
$vswhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\vswhere.exe'
$vs = & $vswhere -latest -products '*' -property installationPath
if (-not $vs) {
  throw 'Visual Studio 2022 was not found.'
}
$vcvarsall = Join-Path $vs 'VC\Auxiliary\Build\vcvarsall.bat'
$output = Join-Path $repository '.build\out\Products\Release-windows-aarch64'
$testOutput = Join-Path $repository '.build\WindowsAPOTests'
New-Item -ItemType Directory -Path $testOutput -Force | Out-Null
$compilerCommand = @(
  ('call "{0}" arm64 >nul' -f $vcvarsall),
  ('swift build -c release --product DSPWindowsAPOCore -Xcc -I"{0}\include" -Xlinker /LIBPATH:"{0}\lib"' -f $vcpkg),
  ('cl /nologo /O2 /std:c++17 /EHsc /LD /I"{0}" "{0}\DSPMonitorAPO.cpp" /Fo:"{1}\DSPMonitorAPO.obj" /link /OUT:"{1}\DSPMonitorAPO.dll" /IMPLIB:"{1}\DSPMonitorAPO.lib" /MANIFEST:NO /EXPORT:DllGetClassObject,PRIVATE /EXPORT:DllCanUnloadNow,PRIVATE /EXPORT:DllRegisterServer,PRIVATE /EXPORT:DllUnregisterServer,PRIVATE ole32.lib advapi32.lib audiobaseprocessingobject.lib uuid.lib' -f $PSScriptRoot, $output),
  ('cl /nologo /O2 /std:c++17 /EHsc "{0}\DSPMonitorAPOInstaller.cpp" /Fo:"{1}\DSPMonitorAPOInstaller.obj" /link /OUT:"{1}\DSPMonitorAPOInstaller.exe" ole32.lib advapi32.lib propsys.lib uuid.lib' -f $PSScriptRoot, $output),
  ('cl /nologo /O2 /std:c++17 /EHsc /I"{0}" "{1}\Tests\WindowsAPOAggregationTest.cpp" /Fo:"{2}\WindowsAPOAggregationTest.obj" /link /OUT:"{2}\WindowsAPOAggregationTest.exe" ole32.lib' -f $PSScriptRoot, $repository, $testOutput)
) -join ' && '

Push-Location $repository
try {
  & $env:ComSpec /c $compilerCommand
  if ($LASTEXITCODE -ne 0) {
    throw "Windows APO build failed with exit code $LASTEXITCODE."
  }
  $targetInfo = & swift -print-target-info | ConvertFrom-Json
  $runtimeDirectory = $targetInfo.paths.runtimeLibraryPaths |
    Where-Object { Test-Path (Join-Path $_ 'Foundation.dll') } |
    Select-Object -First 1
  if (-not $runtimeDirectory) {
    throw 'Unable to locate the Swift Windows runtime DLLs.'
  }
  Get-ChildItem -LiteralPath $runtimeDirectory -Filter '*.dll' -File |
    Where-Object { $_.Name -notmatch '^(msvcp|vcruntime|ucrtbase)' } |
    Copy-Item -Destination $output -Force
  Copy-Item (Join-Path $vcpkg 'bin\fftw3.dll') $output -Force
  Copy-Item (Join-Path $vcpkg 'bin\fftw3f.dll') $output -Force
  $aggregationTest = Join-Path $testOutput 'WindowsAPOAggregationTest.exe'
  & $aggregationTest (Join-Path $output 'DSPMonitorAPO.dll')
  if ($LASTEXITCODE -ne 0) {
    throw "Windows APO aggregation test failed with exit code $LASTEXITCODE."
  }
} finally {
  Pop-Location
}
