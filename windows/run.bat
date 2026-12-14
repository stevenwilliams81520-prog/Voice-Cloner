@echo off
cd /d "%~dp0"
title Voice Cloner
if not exist venv (
    echo Run install.bat first.
    pause
    exit /b 1
)
call venv\Scripts\activate.bat
echo Starting Voice Cloner - your browser will open at http://127.0.0.1:7860
echo (First generate downloads the model, a few GB - only once.)
echo Close this window to stop.
python app.py
pause
