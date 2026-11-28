@echo off
chcp 65001 >nul
setlocal EnableDelayedExpansion

cd /d "%~dp0"
set "SCRIPT=%~dp0server\mouse_server.py"

if not exist "%SCRIPT%" (
    echo [错误] 未找到服务端脚本：%SCRIPT%
    pause
    exit /b 1
)

rem 1. 优先尝试标准 Python Launcher (pyw / py)
py -3 -c "import sys" >nul 2>&1
if %errorlevel%==0 (
    where pyw >nul 2>&1
    if !errorlevel!==0 (
        start "" pyw -3 "%SCRIPT%"
        exit /b 0
    )
    py -3 "%SCRIPT%"
    if not !errorlevel!==0 pause
    exit /b !errorlevel!
)

rem 2. 尝试 PATH 中有效的 pythonw / python（跳过 Microsoft Store 空占位符）
python -c "import sys" >nul 2>&1
if %errorlevel%==0 (
    where pythonw >nul 2>&1
    if !errorlevel!==0 (
        start "" pythonw "%SCRIPT%"
        exit /b 0
    )
    python "%SCRIPT%"
    if not !errorlevel!==0 pause
    exit /b !errorlevel!
)

rem 3. 兼容检测本机常见 Python 3 安装目录
for %%P in (
    "%LOCALAPPDATA%\Programs\Python\Python313\pythonw.exe"
    "%LOCALAPPDATA%\Programs\Python\Python312\pythonw.exe"
    "%LOCALAPPDATA%\Programs\Python\Python311\pythonw.exe"
    "%LOCALAPPDATA%\Programs\Python\Python310\pythonw.exe"
    "%USERPROFILE%\.hub\runtimes\python\pythonw.exe"
    "%USERPROFILE%\.hub\runtimes\python\python.exe"
) do (
    if exist %%~P (
        start "" %%~P "%SCRIPT%"
        exit /b 0
    )
)

echo ========================================================
echo  未检测到可用的 Python 3 环境！
echo  请前往 https://www.python.org/downloads/ 下载安装 Python 3
echo  （安装时请勾选 "Add Python to PATH"）。
echo ========================================================
pause
exit /b 1
