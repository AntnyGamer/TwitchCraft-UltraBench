@echo off
setlocal
cd /d "%~dp0"
title TwitchCraft UltraBench - Offline Self Check
set "PSModulePath=%SystemRoot%\System32\WindowsPowerShell\v1.0\Modules;%ProgramFiles%\WindowsPowerShell\Modules"
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0CHECK-TOOL.ps1"
if errorlevel 1 (
  echo CHECK FAILED. Please share the error message.
) else (
  echo CHECK PASSED. You can now use START-MICRO.cmd or START-EVERYTHING.cmd.
)
echo.
pause
