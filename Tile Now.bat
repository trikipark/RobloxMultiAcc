@echo off
powershell.exe -NoProfile -STA -ExecutionPolicy Bypass -File "%~dp0MultiRoblox.ps1" -TileOnly
if errorlevel 1 pause
