@echo off
setlocal
cd /d "%~dp0"
title Voice Cloner - Install

echo ============================================
echo   Voice Cloner - install
echo   (safe to run again - it skips what's done)
echo ============================================
echo.

REM Needs Python 3.11 (the 3.11.9 Windows installer). Uses the Windows "py" launcher.
py -3.11 --version >nul 2>&1
if errorlevel 1 (
    echo Python 3.11 not found.
    echo Install it from https://www.python.org/downloads/release/python-3119/
    echo  - "Windows installer (64-bit)", tick "Add python.exe to PATH"
    echo Then run install.bat again.
    pause
    exit /b 1
)

set GPU=0
nvidia-smi >nul 2>&1
if not errorlevel 1 set GPU=1

REM ---------------------------------------------------------------- 1. Chatterbox + app
echo [1/2] Chatterbox and the app...
if not exist venv py -3.11 -m venv venv
call venv\Scripts\activate.bat
python -m pip install --upgrade pip wheel -q
pip install chatterbox-tts soundfile faster-whisper
if errorlevel 1 goto failed

if "%GPU%"=="1" (
    for /f %%v in ('python -c "import torch;print(torch.__version__.split('+')[0])"') do set TV=%%v
    python -c "import torch,sys;sys.exit(0 if torch.cuda.is_available() else 1)"
    if errorlevel 1 (
        echo NVIDIA GPU found - installing CUDA build of torch...
        call :cudatorch
    )
)
call venv\Scripts\deactivate.bat

REM ---------------------------------------------------------------- 2. OmniVoice (own environment)
echo.
echo [2/2] OmniVoice (Welsh + 600 languages)...
if not exist venv_omni py -3.11 -m venv venv_omni
call venv_omni\Scripts\activate.bat
python -m pip install --upgrade pip wheel -q
if "%GPU%"=="1" (
    pip install torch==2.8.0 torchaudio==2.8.0 --index-url https://download.pytorch.org/whl/cu128
) else (
    pip install torch==2.8.0 torchaudio==2.8.0
)
if errorlevel 1 goto failed
pip install omnivoice soundfile
if errorlevel 1 goto failed
python -c "import torch;print('OmniVoice GPU working:', torch.cuda.is_available())"
call venv_omni\Scripts\deactivate.bat

echo.
echo ============================================
echo   Done! Double-click run.bat to start.
echo ============================================
pause
exit /b 0

:cudatorch
echo Installing CUDA build of torch %TV%...
pip install --force-reinstall --no-deps torch==%TV% torchaudio==%TV% --index-url https://download.pytorch.org/whl/cu126
if errorlevel 1 pip install --force-reinstall --no-deps torch==%TV% torchaudio==%TV% --index-url https://download.pytorch.org/whl/cu128
exit /b 0

:failed
echo.
echo Install failed - see the message above, and send me a screenshot.
pause
exit /b 1
