@echo off
setlocal
cd /d "%~dp0"
title TwitchCraft UltraBench - UNATTENDED AUTOMATED SUITE
set "PSModulePath=%SystemRoot%\System32\WindowsPowerShell\v1.0\Modules;%ProgramFiles%\WindowsPowerShell\Modules"
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoLogo -NoProfile -Sta -ExecutionPolicy Bypass -File "%~dp0Run-Everything.ps1" -Unattended %*
set "RESULT=%ERRORLEVEL%"
if not "%RESULT%"=="0" (
  echo.
  echo ERROR: The unattended benchmark stopped. Check the message above or Results folder.
  echo No user input is required; close any existing TwitchCraft before starting.
) else (
  echo.
  echo Automated benchmark finished. Results are in the Results folder.
)
exit /b %RESULT%
