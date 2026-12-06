@echo off
title smart app control
rem smart app ctrl

echo opening
start "" "windowsdefender://smartapp/"

if errorlevel 1 (
    echo.
    echo coudlnt open. opening ^& browser ctrl instd
    start "" "windowsdefender://appbrowser/"
)

timeout /t 2 /nobreak >nul
exit