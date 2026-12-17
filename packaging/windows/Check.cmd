@echo off
rem Double-clicked (no arguments): keep the window open to read the report.
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0check.ps1" %*
set result=%errorlevel%
if "%~1"=="" pause
exit /b %result%
