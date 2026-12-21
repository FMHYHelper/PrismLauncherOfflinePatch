@echo off
rem Double-click wrapper: make your usual Prism Launcher shortcuts run the
rem launch check. Existing Desktop/Start Menu/taskbar shortcuts are retargeted
rem in place and backed up; if none point at the install, "Prism Launcher
rem (patched)" shortcuts are created instead. update-launch-disable.cmd puts
rem the originals back or removes those fallbacks.
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0update-patcher.ps1" enable-launch %*
pause
