@echo off
rem Double-click launcher: opens the amd-hkids-fix menu. No administrator rights needed.
rem Run from inside the zip, Windows unpacks only this file, so the script is missing.
if not exist "%~dp0amd-hkids-fix.ps1" goto notextracted
rem The path goes through an environment variable, so a quote in it can't break the command.
set "AMD_HKIDS_FIX_SCRIPT=%~dp0amd-hkids-fix.ps1"
powershell -NoProfile -ExecutionPolicy Bypass -Command "& $env:AMD_HKIDS_FIX_SCRIPT"
echo.
pause
exit /b

:notextracted
echo amd-hkids-fix.ps1 is not next to this file.
echo.
echo Extract the whole zip first: right-click amd-hkids-fix.zip and choose "Extract All",
echo then run Fix-Slow-Apps.cmd from the extracted folder.
echo.
pause
exit /b 1
