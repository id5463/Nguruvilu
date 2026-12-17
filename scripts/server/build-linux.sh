#!/bin/bash
# 在 WSL 里编 Linux 版 ngu（服务器/无界面用）。**服务器上永远不编译**，二进制在这里出。
#
# 用法（Windows 侧）：
#   wsl -d Ubuntu -- bash -lc "bash /mnt/i/guruvilu-v2/scripts/server/build-linux.sh"
#
# 做的事：把源码同步进 WSL 自己的盘（ext4，在 SSD 上，比 /mnt/i 的 HDD 快），
# cargo 离线编（依赖已在缓存里），产物拷到仓库的 tmp/ngu-linux。
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
SRC=$(cd "$HERE/../.." && pwd)
DST="$HOME/ngu-build"                 # WSL 里的构建目录（ext4，SSD）
OUT="$SRC/tmp/ngu-linux"              # 产物：拷回仓库 tmp

mkdir -p "$DST" "$SRC/tmp"
for part in Cargo.toml Cargo.lock build.rs host lua ui; do
  if [ -e "$SRC/$part" ]; then
    rm -rf "$DST/$part"
    cp -r "$SRC/$part" "$DST/$part"
  fi
done

cd "$DST" || { echo "进不去 $DST"; exit 1; }
echo "=== cargo build (release, offline) ==="
cargo build --release --no-default-features --offline > build.log 2>&1
CODE=$?
if [ "$CODE" != "0" ]; then
  echo "  失败："
  grep -E "^error" -A4 build.log | head -20
  exit "$CODE"
fi
echo "  成功: $(ls -lh target/release/ngu | awk '{print $5}')"
cp target/release/ngu "$OUT"
echo -n "  产物 $OUT  sha256: "; sha256sum "$OUT" | cut -c1-12
