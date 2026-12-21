@echo off
rem Double-click wrapper: restore the shortcuts retargeted by
rem update-launch-enable.cmd and remove fallback "Prism Launcher (patched)"
rem shortcuts. The helper copy and the log stay in %LocalAppData%\PrismPatcher.
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0update-patcher.ps1" disable-launch %*
pause
