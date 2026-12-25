@echo off
setlocal EnableDelayedExpansion
title capy2api (zuiyi) 一键启动

cd /d "%~dp0"

set "EXE=%~dp0capy2api.exe"
if not exist "%EXE%" (
  echo [错误] 找不到 capy2api.exe，请确认压缩包已完整解压到本目录。
  pause
  exit /b 1
)

echo.
echo  ============================================
echo    capy2api (zuiyi233) - Capy 免费模型网关
echo  ============================================
echo.

rem ---------- 1. 配置检查 ----------
if not exist "%CD%\config.json" goto :no_cfg

set "LISTEN=127.0.0.1:8791"
set "APIKEY="
set "CFG=%CD%\config.json"
for /f "usebackq tokens=1,* delims=:" %%a in (`findstr /r /c:"listen" "%CFG%"`) do call :parse_listen "%%b"
for /f "usebackq tokens=1,* delims=:" %%a in (`findstr /r /c:"api_key" "%CFG%"`) do call :parse_key "%%b"

if "!LISTEN!"=="" set "LISTEN=127.0.0.1:8791"
for /f "tokens=1 delims=:" %%h in ("!LISTEN!") do set "HOST=%%h"
if "!HOST!"=="" set "HOST=127.0.0.1"
for /f "tokens=2 delims=:" %%p in ("!LISTEN!") do set "PORT=%%p"
if "!PORT!"=="" set "PORT=8791"
set "BASE=http://!HOST!:!PORT!"
if "!HOST!"=="0.0.0.0" set "BASE=http://127.0.0.1:!PORT!"
goto :check_port

:no_cfg
echo [错误] 缺少 config.json。请重新解压完整压缩包，或手动运行 capy2api.exe 生成配置。
pause
exit /b 1

rem ---------- 2. 端口占用检测 ----------
:check_port
set "BUSY="
for /f "tokens=5" %%i in ('netstat -ano ^| findstr /r /c:"TCP.*:!PORT! .*LISTENING"') do set "BUSY=%%i"
if defined BUSY goto :port_busy
goto :do_start

:port_busy
echo.
echo [警告] 端口 !PORT! 已被其他程序占用（PID !BUSY!），无法启动 capy2api。
echo        请关闭占用程序，或修改 config.json 里的 listen 端口后重试。
echo.
pause
exit /b 1

:do_start
rem ---------- 3. 可选代理（proxy.txt 第一行写代理地址，如 http://127.0.0.1:7890） ----------
set "PROXY="
if exist "%CD%\proxy.txt" (
  for /f "usebackq delims=" %%a in ("%CD%\proxy.txt") do (
    set "LINE=%%a"
    if not defined PROXY (
      if not "!LINE!"=="" (
        if not "!LINE:~0,1!"=="#" set "PROXY=!LINE!"
      )
    )
  )
)
if defined PROXY (
  set "HTTP_PROXY=!PROXY!"
  set "HTTPS_PROXY=!PROXY!"
  set "http_proxy=!PROXY!"
  set "https_proxy=!PROXY!"
  set "NO_PROXY=127.0.0.1,localhost,::1"
  set "no_proxy=127.0.0.1,localhost,::1"
  echo [信息] 出站代理: !PROXY!
) else (
  echo [信息] 未配置代理，直连 Capy（-ads 模型在国内不可用）
)

rem ---------- 3.1 启动 ----------
echo [1/2] 正在启动 capy2api ...
start "capy2api" /min "%EXE%" -config "%CD%\config.json"

set "OK="
for /L %%i in (1,1,20) do (
  if not defined OK (
    curl -s -o nul --max-time 1 "!BASE!/healthz" && set "OK=1"
    if not defined OK ping -n 2 127.0.0.1 >nul
  )
)

if not defined OK goto :start_fail
goto :started

:start_fail
echo [错误] 服务未能在 20 秒内启动，请查看弹出的日志窗口。
pause
exit /b 1

:started
rem ---------- 4. 打开面板并打印接入信息 ----------
echo [2/2] 启动成功！
echo.
echo  --------------------------------------------
echo    管理面板 : !BASE!/panel/
echo    OpenAI   : !BASE!/v1
echo    Anthropic: !BASE!
echo  --------------------------------------------
echo.
echo  面板登录密钥（也是 API Key）:
echo    !APIKEY!
echo.
echo  下一步：打开面板，在「账号登录」填 Capy 邮箱 + 密码（或验证码）导入账号。
echo  关闭本窗口不会停止服务，停止服务请运行 stop.bat。
echo.

rem 浏览器打开失败（无桌面/远程环境）不影响服务运行
start "" "!BASE!/panel/" 2>nul

pause
exit /b 0

rem ---------- 解析 listen ----------
:parse_listen
set "RAW=%~1"
for /f "tokens=1 delims=," %%x in ("!RAW!") do set "OUT=%%x"
set "OUT=!OUT:}=!"
set "OUT=!OUT:"=!"
set "OUT=!OUT: =!"
set "LISTEN=!OUT!"
exit /b 0

rem ---------- 解析 api_key ----------
:parse_key
set "RAW=%~1"
for /f "tokens=1 delims=," %%x in ("!RAW!") do set "OUT=%%x"
set "OUT=!OUT:}=!"
set "OUT=!OUT:"=!"
set "OUT=!OUT: =!"
set "APIKEY=!OUT!"
exit /b 0
