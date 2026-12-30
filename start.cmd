@echo off
start "" wscript.exe "%~dp0run-hidden.vbs"
echo Started.
timeout /t 2 >nul
