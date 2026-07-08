@echo off
setlocal
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0scripts\start_latest_hidden.ps1" %*
exit /b %ERRORLEVEL%
