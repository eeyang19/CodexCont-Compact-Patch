@echo off
setlocal
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0scripts\rollback_service.ps1" %*
exit /b %ERRORLEVEL%
