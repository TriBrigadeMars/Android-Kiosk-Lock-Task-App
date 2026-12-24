@echo off
setlocal
cd /d "%~dp0"
REM Supply --serial TABLET to exit kiosk mode on a specific tablet.
if exist ".venv\Scripts\python.exe" (
    ".venv\Scripts\python.exe" "%~dp0provisioning.py" exit %*
) else (
    py -3 "%~dp0provisioning.py" exit %*
)
exit /b %errorlevel%
