@echo off
setlocal
cd /d "%~dp0"
echo Quick synthetic test: Normal and Low Resource, visible/minimized, idle/stress.
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0Run-SyntheticBench.ps1" -Suite Quick -Minutes 2
if errorlevel 1 (echo Benchmark failed. Review messages above.)
pause
