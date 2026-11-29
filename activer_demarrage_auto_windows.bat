@echo off
chcp 65001 >nul
set "STARTUP_DIR=%APPDATA%\Microsoft\Windows\Start Menu\Programs\Startup"
set "TARGET=%~dp0lancer_arriere_plan_windows.vbs"
set "SHORTCUT=%STARTUP_DIR%\AppleTV_Souvenirs.lnk"

powershell -NoProfile -Command "$s=(New-Object -ComObject WScript.Shell).CreateShortcut('%SHORTCUT%'); $s.TargetPath='wscript.exe'; $s.Arguments='\"%TARGET%\"'; $s.WorkingDirectory='%~dp0'; $s.Save()"
echo [OK] Le serveur demarrera automatiquement en arriere-plan au demarrage de Windows.
echo Raccourci cree : %SHORTCUT%
pause
