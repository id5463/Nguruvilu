#!/bin/bash
# 在 WSL 里编 Linux 版 ngu（服务器/无界面用）。**服务器上永远不编译**，二进制在这里出。
#
# 用法（Windows 侧）：
#   wsl -d Ubuntu -- bash -lc "bash /mnt/i/guruvilu-v2/scripts/server/build-linux.sh"
#
# 做的事：把源码同步进 WSL 自己的盘（ext4，在 SSD 上，比 /mnt/i 的 HDD 快），
# cargo 离线编（依赖已在缓存里），产物拷到仓库的 tmp/ngu-linux。
#
# # 为什么用 --no-default-features
#
# `gui` feature 就是 tao + wry（webkit2gtk 那一套）。服务器/容器里没有 webkit2gtk，
# 开着它连依赖都拉不下来；关掉以后只编内核和 HTTP 服务，出来的二进制照样能跑 `--serve`，
# 只是没有窗口模式。这也是 Cargo.toml 里两段注释说的那条路。
#
# # 为什么 CARGO_TARGET_DIR 必须显式钉在这儿
#
# 规矩是"target 放 SSD，别往 I:（那块 HDD）写"。Windows 侧设了 CARGO_TARGET_DIR=C:\ngu-target，
# 但那是 Windows 环境变量，WSL 里是空的；反过来，如果有人在 WSL 里 export 了一个
# /mnt/i/... 的 CARGO_TARGET_DIR，cargo 就会老老实实往 HDD 上编译（慢十倍，还把仓库
# 的盘写满）。所以这里显式设成 $DST/target 并在编译前断言它不是 /mnt/i 下的。
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
SRC=$(cd "$HERE/../.." && pwd)
DST="$HOME/ngu-build"                 # WSL 里的构建目录（ext4，SSD）
OUT="$SRC/tmp/ngu-linux"              # 产物：拷回仓库 tmp

# 外部传进来的 CARGO_TARGET_DIR 只用来报告，不参与构建：一律钉成 $DST/target（ext4）。
# 这里先把"有人把它指到 /mnt/i（HDD）"这件事说出来 —— 不静默改掉，否则下一份脚本又会把
# 它设回去；然后断言真正的 target 不在 /mnt/i 下。
INCOMING="${CARGO_TARGET_DIR:-}"
case "$INCOMING" in
  /mnt/i/*|/mnt/i)
    echo "  注意：环境里的 CARGO_TARGET_DIR=$INCOMING 在 I:（HDD）上 —— 规矩是 target 放 SSD，"
    echo "        这里忽略它，改用 $DST/target（ext4）"
    ;;
esac
export CARGO_TARGET_DIR="$DST/target"
case "$CARGO_TARGET_DIR" in
  /mnt/i/*|/mnt/i)
    echo "CARGO_TARGET_DIR=$CARGO_TARGET_DIR 在 I:（HDD）上 —— 拒绝（规矩：target 放 SSD）"
    exit 1
    ;;
esac

mkdir -p "$DST" "$SRC/tmp"
# 逐个拷（不是整目录 cp）：只拷 build.rs 真会读的东西 —— Cargo.toml / Cargo.lock / build.rs /
# host / lua / ui/dist。**不拷 ui/ 整个目录**：里面有 node_modules（~69MB，上千个文件），
# build.rs 只 collect ui/dist，每跑一次都把它拷进 WSL 是纯浪费（而且 HDD 上读得慢）。
for part in Cargo.toml Cargo.lock build.rs host lua; do
  if [ -e "$SRC/$part" ]; then
    rm -rf "${DST:?}/$part"
    cp -r "$SRC/$part" "$DST/$part"
  fi
done
if [ -d "$SRC/ui/dist" ]; then
  rm -rf "${DST:?}/ui"
  mkdir -p "$DST/ui"
  cp -r "$SRC/ui/dist" "$DST/ui/dist"
else
  echo "注意：$SRC/ui/dist 不存在 —— 二进制里会没有界面（先 cd ui && npm run build）"
fi

cd "$DST" || { echo "进不去 $DST"; exit 1; }
echo "=== cargo build (release, offline, --no-default-features) ==="
echo "  target: $CARGO_TARGET_DIR"
# cargo 失败要用它自己的退出码退出去，同时别把 build.log 丢了 —— 所以走 if 而不是 $?。
if ! cargo build --release --no-default-features --offline > build.log 2>&1; then
  echo "  失败："
  grep -E "^error" -A4 build.log | head -20 || tail -20 build.log
  exit 1
fi
BUILT="$CARGO_TARGET_DIR/release/ngu"
if [ ! -f "$BUILT" ]; then
  echo "  编译说成功，但 $BUILT 不存在 —— 没东西可拷"
  exit 1
fi
echo "  成功: $(ls -lh "$BUILT" | awk '{print $5}')"
cp "$BUILT" "$OUT"
echo -n "  产物 $OUT  sha256: "; sha256sum "$OUT" | cut -c1-12
