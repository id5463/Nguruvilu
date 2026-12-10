@echo off
REM Nguruvilu v2 launcher. Double-click this file.
REM
REM Every path is derived from %~dp0, so the whole folder can be moved anywhere.
REM
REM This file is deliberately ASCII-only. A .cmd written in UTF-8 is parsed by
REM cmd.exe with the *console* code page (936 on a Chinese Windows), so the bytes
REM of a Chinese comment get read as garbage -- and when a trailing byte swallows
REM the CR, the next fragment is executed as a command instead of being a comment.
REM That is exactly how this launcher died once with
REM "not recognized as an internal or external command". Keep it ASCII.

setlocal
cd /d "%~dp0"

set "NGU=%~dp0ngu.exe"
if not exist "%NGU%" (
  echo ngu.exe not found: %~dp0ngu.exe
  echo Build it first: cargo build --release --offline
  pause
  exit /b 1
)

if not exist "%~dp0ui\dist\index.html" (
  echo ui\dist\index.html not found: %~dp0ui\dist\index.html
  echo Build it first: cd ui ^&^& npm run build
  pause
  exit /b 1
)

REM Print which build this is. UTF-8 for that one file only; the batch itself
REM stays ASCII so this cannot break parsing.
if exist "%~dp0VERSION.txt" (
  chcp 65001 >nul 2>nul
  echo.
  type "%~dp0VERSION.txt"
  echo.
)

REM No arguments means "open the window". Closing the window ends the process,
REM so nothing here needs to wait for a port.
"%NGU%"

if errorlevel 1 (
  echo.
  echo Something went wrong. The error message is above.
  pause
)

endlocal
