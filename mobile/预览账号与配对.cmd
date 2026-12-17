@echo off
python -I -B "%~dp0accounts_preview.py"
if errorlevel 1 pause
