@echo off
rem Opens the PC setup window (it asks for administrator itself). See windows\updater\README.md
start "" powershell.exe -NoProfile -STA -ExecutionPolicy Bypass -WindowStyle Hidden -File "%~dp0windows\updater\Show-SetupWindow.ps1"
