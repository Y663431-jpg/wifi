@echo off
chcp 65001 >nul
setlocal EnableDelayedExpansion

cd /d "%~dp0"
set "SCRIPT=%~dp0server\mouse_server.py"

if not exist "%SCRIPT%" (
    echo [错误] 未找到服务端脚本："%SCRIPT%"
    pause
    exit /b 1
)

set "PY_EXE="
set "PYW_EXE="

rem 优先使用项目自己的 Python 环境，确保发图、截图和蓝牙使用同一组依赖
if exist "%~dp0.venv\Scripts\python.exe" (
    "%~dp0.venv\Scripts\python.exe" -c "import sys" >nul 2>&1
    if !errorlevel!==0 set "PY_EXE=%~dp0.venv\Scripts\python.exe"
)

rem 1. 优先检查系统 py 启动器
where py >nul 2>&1
if not defined PY_EXE if !errorlevel!==0 (
    py -3 -c "import sys" >nul 2>&1
    if !errorlevel!==0 (
        for /f "delims=" %%I in ('py -3 -c "import sys; print(sys.executable)"') do set "PY_EXE=%%I"
    )
)

rem 2. 检查 PATH 中真实可用的 python（跳过 Microsoft Store 空壳占位符）
if not defined PY_EXE (
    for /f "delims=" %%I in ('where python 2^>nul') do (
        if not defined PY_EXE (
            echo %%I | findstr /i "WindowsApps" >nul 2>&1
            if errorlevel 1 (
                "%%I" -c "import sys" >nul 2>&1
                if !errorlevel!==0 set "PY_EXE=%%I"
            )
        )
    )
)

rem 3. 检查本机常见 Python 3 安装目录（兼容中文用户名与 .hub 运行时）
if not defined PY_EXE (
    for %%P in (
        "%USERPROFILE%\.hub\runtimes\python\python.exe"
        "%LOCALAPPDATA%\Programs\Python\Python313\python.exe"
        "%LOCALAPPDATA%\Programs\Python\Python312\python.exe"
        "%LOCALAPPDATA%\Programs\Python\Python311\python.exe"
        "%LOCALAPPDATA%\Programs\Python\Python310\python.exe"
    ) do (
        if not defined PY_EXE (
            if exist "%%~P" (
                "%%~P" -c "import sys" >nul 2>&1
                if !errorlevel!==0 set "PY_EXE=%%~P"
            )
        )
    )
)

if not defined PY_EXE (
    echo ========================================================
    echo  未检测到可用的 Python 3 环境！
    echo  请确认已安装 Python 3，或检查 %USERPROFILE%\.hub\runtimes\python
    echo ========================================================
    pause
    exit /b 1
)

rem 查找同目录下的 pythonw.exe 用于无黑窗启动 GUI
for %%D in ("!PY_EXE!") do set "PY_DIR=%%~dpD"
if exist "!PY_DIR!pythonw.exe" set "PYW_EXE=!PY_DIR!pythonw.exe"

rem 支持 --check 仅做环境自检而不启动服务
if /i "%~1"=="--check" (
    echo [自检通过] 工作目录: "%CD%"
    echo [自检通过] SCRIPT:   "!SCRIPT!"
    echo [自检通过] PY_EXE:   "!PY_EXE!"
    echo [自检通过] PYW_EXE:  "!PYW_EXE!"
    "!PY_EXE!" -c "from PIL import Image, ImageOps, BmpImagePlugin, JpegImagePlugin, PngImagePlugin" >nul 2>&1
    if errorlevel 1 (
        echo [发图不可用] 请运行 "!PY_EXE!" -m pip install -r server\requirements.txt
        exit /b 1
    )
    echo [自检通过] Pillow JPEG / PNG / BMP
    exit /b 0
)

rem 先快速做一次语法检查，若脚本有错直接弹窗/停留显示错误
"!PY_EXE!" -m py_compile "!SCRIPT!" "%~dp0server\image_paste.py" "%~dp0server\screen_capture.py"
if errorlevel 1 (
    echo [错误] 服务端脚本检查失败，请查看上方报错信息。
    pause
    exit /b 1
)

if defined PYW_EXE (
    start "WifiTouchMouse" /D "%~dp0" "!PYW_EXE!" "!SCRIPT!"
    if errorlevel 1 (
        echo [错误] 启动 pythonw.exe 失败！尝试以控制台模式启动...
        "!PY_EXE!" "!SCRIPT!"
        if errorlevel 1 pause
    )
    exit /b 0
)

"!PY_EXE!" "!SCRIPT!"
if errorlevel 1 (
    echo [错误] 服务端异常退出（错误码 !errorlevel!）。
    pause
    exit /b 1
)
exit /b 0
