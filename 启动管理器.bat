@echo off
chcp 65001 >nul 2>nul
cd /d "%~dp0"

echo ==========================================
echo ComfyUI 多实例管理器启动中
echo ==========================================
echo.

if not exist "manager.ps1" (
    echo 错误：找不到 manager.ps1
    pause >nul
    exit /b 1
)

powershell -NoProfile -ExecutionPolicy Bypass -WindowStyle Normal -File "manager.ps1"

echo.
pause