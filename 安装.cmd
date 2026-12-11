@echo off
REM Double-click this to install nguruvilu v2 (copy ngu.exe + create shortcuts).
REM
REM ASCII only, and for the same reason as the launcher: cmd.exe parses a .cmd
REM with the console code page (936 on a Chinese Windows), so UTF-8 Chinese
REM inside the file breaks line parsing and one line gets executed as a command.

setlocal
cd /d "%~dp0"

where pwsh >nul 2>nul
if errorlevel 1 (
  echo PowerShell 7 ^(pwsh^) not found. Install it, or run:
  echo   powershell -NoProfile -File "%~dp0install.ps1"
  pause
  exit /b 1
)

pwsh -NoProfile -ExecutionPolicy Bypass -File "%~dp0install.ps1" %*
echo.
pause
endlocal
