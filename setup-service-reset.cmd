@echo off
rem One-time setup for the service-reset channel. Requires administrator.
net session >nul 2>&1
if %errorlevel%==0 (
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0setup-service-reset.ps1"
) else (
    echo Requesting administrator rights...
    powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "Start-Process -FilePath '%~dp0setup-service-reset.cmd' -Verb RunAs"
)
pause
