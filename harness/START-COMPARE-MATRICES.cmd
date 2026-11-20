@echo off
setlocal
cd /d "%~dp0"
title TwitchCraft UltraBench - Compare two benchmark matrices
powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0Compare-Matrices.ps1"
if errorlevel 1 (
  echo.
  echo Comparison did not complete; read the error above.
)
echo.
pause
