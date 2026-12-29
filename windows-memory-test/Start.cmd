@echo off
setlocal
title InstallCheck V2 - RAM and installation test
set "stick=Unknown"
if /I "%~1"=="A" set "stick=A"
if /I "%~1"=="B" set "stick=B"
echo InstallCheck V2 - 20 rounds. Ctrl+C to stop.
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -ExecutionPolicy RemoteSigned -File "%~dp0InstallCheckV2.ps1" -Label "%stick%"
set "rc=%errorlevel%"
echo.
if "%rc%"=="0" (color 0A & echo PASS - All rounds completed.)
if "%rc%"=="1" (color 0C & echo MISMATCH - Data differences detected.)
if not "%rc%"=="1" if not "%rc%"=="0" (color 0E & echo ERROR - Test incomplete.)
echo Log: %~dp0Full-*.txt
pause
exit /b %rc%
