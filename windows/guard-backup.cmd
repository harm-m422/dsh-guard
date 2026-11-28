@echo off
rem dsh-guard backup for Windows -- native, no bash/rsync/zstd needed.
rem
rem   guard-backup.cmd create --json
rem   guard-backup.cmd list --json
rem   guard-backup.cmd restore <id> --dry-run --json
rem
rem Exit codes are passed through (2 = usage, 3 = not found) so the panel can tell them apart.
chcp 65001 >nul
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0dsh-guard-backup.ps1" %*
set RC=%ERRORLEVEL%
if "%~1"=="" pause
exit /b %RC%
