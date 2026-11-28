@echo off
setlocal
cd /d "%~dp0"
title RAHBAR Demo Launcher

set "OPEN_BROWSER=-OpenBrowser"
set "NO_PAUSE=0"

:parse_args
if "%~1"=="" goto run
if /I "%~1"=="--no-browser" set "OPEN_BROWSER="
if /I "%~1"=="--no-pause" set "NO_PAUSE=1"
shift
goto parse_args

:run
echo ========================================================================
echo   RAHBAR - Starting Local Kubernetes Demo Stack
echo ========================================================================
echo.

powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0scripts\demo-up.ps1" %OPEN_BROWSER%
set "EXIT_CODE=%ERRORLEVEL%"

echo.
if %EXIT_CODE% EQU 0 (
  echo [READY] Open http://localhost:3000 for the Chat UI or http://localhost:8000/docs for Swagger UI.
  echo         To stop cleanly later, run: .\scripts\demo-down.ps1
) else (
  echo [ERROR] Demo startup exited with code %EXIT_CODE%. Check the output above.
)

if "%NO_PAUSE%"=="0" (
  echo.
  pause
)

exit /b %EXIT_CODE%
