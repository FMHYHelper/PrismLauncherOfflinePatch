@echo off
rem Double-click wrapper: remove the "Prism Launcher (patched)" shortcuts.
rem The helper copy and the log stay in %LocalAppData%\PrismPatcher.
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0update-patcher.ps1" disable-launch %*
pause
