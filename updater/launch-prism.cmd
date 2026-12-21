@echo off
rem Double-click wrapper: check for a newer patched build, then start Prism.
rem The shortcut retargeted or made by update-launch-enable.cmd does the same
rem without a console window. If this file sits next to prismlauncher.exe, the
rem helper finds the install even before the first manual update.
setlocal
set "HERE=%~dp0"
set "DIRARG="
if exist "%HERE%prismlauncher.exe" set DIRARG=-Dir "%~dp0."
start "" powershell.exe -NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "%HERE%update-patcher.ps1" launch %DIRARG% %*
endlocal
