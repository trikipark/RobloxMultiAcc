@echo off
title Raid Link
if not exist "%~dp0RaidLink.ps1" (
  echo Unzip the whole folder first: right-click the zip file and choose Extract All.
  pause
  exit /b
)
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0RaidLink.ps1"
if errorlevel 1 pause
