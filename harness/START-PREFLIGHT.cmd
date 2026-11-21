@echo off
setlocal
cd /d "%~dp0"
title TwitchCraft UltraBench - LIVE PREFLIGHT
set "PSModulePath=%SystemRoot%\System32\WindowsPowerShell\v1.0\Modules;%ProgramFiles%\WindowsPowerShell\Modules"
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoLogo -NoProfile -Sta -ExecutionPolicy Bypass -File "%~dp0Run-Everything.ps1" -Unattended -PreflightOnly %*
set "RESULT=%ERRORLEVEL%"
echo Preflight exit code %RESULT%. Details are in Results\UNATTENDED-LATEST.log.
exit /b %RESULT%
