@echo off
setlocal
chcp 65001 >nul 2>&1
title IPSW AEA Carrier Bundle Extractor (Windows)

where pwsh.exe >nul 2>&1
if %ERRORLEVEL% EQU 0 (
    pwsh.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0scripts\extract-ipcc.ps1"
) else (
    powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0scripts\extract-ipcc.ps1"
)

set "EXIT_CODE=%ERRORLEVEL%"
echo.
if %EXIT_CODE% NEQ 0 (
    echo [错误] 脚本运行异常退出（退出码：%EXIT_CODE%）。
)
pause
exit /b %EXIT_CODE%
