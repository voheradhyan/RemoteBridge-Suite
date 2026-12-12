@echo off
REM ============================================================================
REM  RemoteBridge - repair printing on the SERVER.
REM
REM  Copy this whole folder onto the server people connect to (not a network drive), then
REM  double-click this file. It asks for administrator rights, reinstalls the
REM  printing part only, checks it, and leaves a report zip on the Desktop.
REM
REM  It does not touch scanning. It never restarts the server.
REM ============================================================================

title RemoteBridge - Repair Printing
color 0B

net session >nul 2>&1
if %errorlevel% neq 0 (
    echo.
    echo   Asking for administrator rights...
    echo   Click YES on the Windows prompt.
    echo.
    REM Passed through the environment, so a folder name with a quote in it cannot break the command.
    set "PB_SELF=%~f0"
    powershell -NoProfile -Command "Start-Process -FilePath $env:PB_SELF -Verb RunAs" 2>nul || (
        echo   Could not ask for administrator rights.
        echo   Right-click REPAIR-PRINTING.bat and choose "Run as administrator".
        pause
    )
    exit /b
)

if not exist "%~dp0Repair-Printing.ps1" (
    echo.
    echo   Repair-Printing.ps1 is missing. Copy the WHOLE folder, then try again.
    echo.
    pause
    exit /b 1
)

powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0Repair-Printing.ps1"

echo.
pause
