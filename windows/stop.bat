@echo off
setlocal EnableDelayedExpansion
title capy2api (zuiyi) 停止服务

cd /d "%~dp0"

rem 读取端口
set "LISTEN=127.0.0.1:8791"
set "CFG=%CD%\config.json"
if exist "%CFG%" (
  for /f "usebackq tokens=1,* delims=:" %%a in (`findstr /r /c:"listen" "%CFG%"`) do call :parse_listen "%%b"
)
for /f "tokens=2 delims=:" %%p in ("!LISTEN!") do set "PORT=%%p"
if "!PORT!"=="" set "PORT=8791"

set "KILLED="

rem 1) 按端口找 PID（仅处理 capy2api.exe）
for /f "tokens=5" %%i in ('netstat -ano ^| findstr /r /c:"TCP.*:!PORT! .*LISTENING"') do (
  for /f "delims=" %%p in ('tasklist /fi "PID eq %%i" /nh 2^>nul') do (
    echo %%p | findstr /i "capy2api.exe" >nul
    if not errorlevel 1 (
      taskkill /f /pid %%i >nul 2>&1
      if not errorlevel 1 set "KILLED=1"
    )
  )
)

rem 2) 兜底：结束同名的 capy2api.exe
if not defined KILLED (
  taskkill /f /im capy2api.exe >nul 2>&1
  if not errorlevel 1 set "KILLED=1"
)

if defined KILLED (
  echo [完成] capy2api 已停止（端口 !PORT!）。
) else (
  echo [提示] 未发现正在运行的 capy2api 进程。
)
pause
exit /b 0

:parse_listen
set "RAW=%~1"
for /f "tokens=1 delims=," %%x in ("!RAW!") do set "OUT=%%x"
set "OUT=!OUT:}=!"
set "OUT=!OUT:"=!"
set "OUT=!OUT: =!"
set "LISTEN=!OUT!"
exit /b 0
