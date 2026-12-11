@echo off
chcp 65001 >nul
rem Double-click or run from a shortcut: health-check the profile plugins,
rem disable the ones that cannot load, then launch the desktop app.
rem Check only, no launch: dsh-guard.cmd -Check
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0dsh-guard.ps1" %*
if errorlevel 1 pause
