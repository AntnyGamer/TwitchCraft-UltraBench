@echo off
cd /d "%~dp0"
echo Real TwitchCraft IRC parsing, token SQLite, UI dispatch and isolated queue diagnostics.
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0Run-SyntheticBench.ps1" -Suite Micro -Minutes 1
if errorlevel 1 echo Benchmark exited with an error. Read the messages above.
pause
