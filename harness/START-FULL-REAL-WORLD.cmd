@echo off
setlocal
cd /d "%~dp0"
title TwitchCraft UltraBench - INTERACTIVE REAL WORLD COVERAGE
powershell.exe -NoLogo -NoProfile -Sta -ExecutionPolicy Bypass -File "%~dp0Run-Everything.ps1"
if errorlevel 1 (echo Interactive run stopped with error. You may resume later.)
echo.
pause
