@echo off
setlocal
cd /d "%SystemRoot%"
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -ExecutionPolicy Bypass -File "%~dp0install.ps1" -RepairLinksOnly
set "result=%errorlevel%"
pause
exit /b %result%
