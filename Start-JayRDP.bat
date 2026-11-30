@echo off
rem Starts JayRDP. Windows will ask for administrator permission - click Yes.
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0JayRDP.ps1"
