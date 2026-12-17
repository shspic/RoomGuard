@echo off
python -I -B "%~dp0preview.py"
if errorlevel 1 pause
