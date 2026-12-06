@echo off
rem Double-click wrapper: create the "Prism Launcher (patched)" shortcuts.
rem The shortcut runs the launch check in a hidden PowerShell, asks before
rem updating, and then starts Prism. Remove it with update-launch-disable.cmd.
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0update-patcher.ps1" enable-launch %*
pause
