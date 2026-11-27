@echo off
setlocal DisableDelayedExpansion
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -ExecutionPolicy Bypass -File "%~dp0Manage-iNodeKeeper.ps1" -Action Uninstall
if not errorlevel 1 exit /b 0
echo iNodeKeeper operation failed. Review the error above.
pause
exit /b 1
