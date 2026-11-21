@echo off
setlocal
cd /d "%~dp0"
TITLE TwitchCraft UltraBench
powershell.exe -NoLogo -NoProfile -Sta -ExecutionPolicy Bypass -File "%~dp0TwitchCraftBench.ps1"
echo.
echo UltraBench has closed. Your TwitchCraft installation was not changed.
pause
