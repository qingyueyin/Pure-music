@echo off
rem Double-click this file to run build_windows.ps1.
rem Arguments are passed through, e.g. build.cmd -Mode 3 -Version 2.4.0
cd /d "%~dp0"
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0build_windows.ps1" %*
