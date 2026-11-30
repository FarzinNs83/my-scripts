@echo off
rem Builds an installer for the build folder you run this in, or the folder you drop on it.
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0win-installer.ps1" %*
pause
