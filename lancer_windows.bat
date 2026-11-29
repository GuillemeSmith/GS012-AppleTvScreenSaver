@echo off
chcp 65001 >nul
cd /d "%~dp0appletv_souvenirs"

where python >nul 2>&1
if errorlevel 1 (
    echo [ERREUR] Python 3 est introuvable. Installez Python depuis https://www.python.org/downloads/
    pause
    exit /b 1
)

echo Demarrage du serveur Apple TV Souvenirs...
start "" http://localhost:8090
python -u server.py
pause
