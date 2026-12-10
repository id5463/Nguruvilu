@echo off
REM Nguruvilu 启动器。双击这个文件就能用。
REM
REM 它做的事：找到 ngu.exe、确认界面文件在、然后把它叫起来。
REM 路径全部从 %~dp0 推出来，所以整个目录搬到哪都能跑。

setlocal
cd /d "%~dp0"

set "NGU=%~dp0ngu.exe"
if not exist "%NGU%" (
  echo 找不到 ngu.exe：%~dp0ngu.exe
  echo 先编译：cargo build --release
  pause
  exit /b 1
)

if not exist "%~dp0ui\dist\index.html" (
  echo 找不到界面文件：%~dp0ui\dist\index.html
  echo 先构建：cd ui ^&^& npm install ^&^& npm run build
  pause
  exit /b 1
)

REM 把这一份是哪个构建打出来。窗口一开就能看见，省得"我到底跑的是哪份"要靠猜
REM —— 上一次正是因为给了一个旧目录，修完还是同样的报错。
if exist "%~dp0VERSION.txt" (
  echo.
  type "%~dp0VERSION.txt"
  echo.
)

REM 不带参数就是开窗口。窗口关掉进程就退，所以这里不需要开浏览器，
REM 也不需要等端口 —— 顺序在程序内部定死了。
"%NGU%"

REM 非正常退出时窗口别立刻关，好让人看到错误信息。
if errorlevel 1 (
  echo.
  echo 出了点问题，上面是错误信息。
  pause
)

endlocal
