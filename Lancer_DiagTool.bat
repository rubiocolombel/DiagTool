@echo off
rem Lance DiagTool N1/N2 sans console et sans blocage de la strategie d'execution
start "" powershell.exe -NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File "%~dp0DiagTool.ps1"
