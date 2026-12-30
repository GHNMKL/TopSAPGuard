@echo off
setlocal
cd /d "%SystemRoot%"
set "extra="
if /i "%~1"=="/noelevate" set "extra=-NoElevate"
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -ExecutionPolicy Bypass -File "%~dp0install.ps1" %extra%
set "result=%errorlevel%"
if not "%result%"=="0" pause
if "%result%"=="0" timeout /t 5 >nul
exit /b %result%
