#!/bin/bash
# 在 WSL 里编服务器要的 Linux 二进制（无界面）。
# 由 wsl.exe 以外层脚本方式调用，避免多层引号把后台命令撕碎。
set -u
cd /home/a/ngu-build || { echo "目录不存在"; exit 1; }

# 保活：WSL 在最后一个进程退出时会关掉整个发行版，把构建一起带走。
pkill -f 'sleep 7200' 2>/dev/null
setsid nohup sleep 7200 > /dev/null 2>&1 < /dev/null &
echo "keeper=$!"

rm -f build.exit
setsid nohup bash -c 'cd /home/a/ngu-build && cargo build --release --no-default-features > build.log 2>&1; echo $? > build.exit' \
  > /dev/null 2>&1 < /dev/null &
echo "builder=$!"

sleep 10
if [ -f build.log ]; then
  echo "--- 日志已出现 ---"
  tail -3 build.log
else
  echo "--- 日志没出现，构建没起来 ---"
fi
