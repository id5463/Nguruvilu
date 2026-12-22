#!/bin/bash
# 服务器端：换内核 lua/ 并重启。**不编译**（内核在仓库里打包，服务器只收 tgz）。
#
# 用法（在 /home/ubuntu/guruvilu2 下）：bash deploy-kernel.sh b2-lua-45.tgz
#
# # 为什么是"先解到临时目录、数够 lua 才换"
#
# 以前这里是嘴里说的"先 rm -rf $R/lua 再解包"：包缺失/损坏时会把服务器上的内核清空
# （踩过一次，服务空转了好几分钟），所以顺序反过来了 —— 解、校验，最后才是换。
#
# # 为什么临时目录建在 $R 里面，而不是 mktemp -d 默认的 /tmp
#
# 换目录靠 mv，而 mv 只有在同一文件系统里才是原子的 rename。临时目录落在 /tmp（另一块
# 文件系统）时 mv 退化成"复制 + 删源"，中途失败就是半个内核。TMP 建在 $R 里以后，
# 两步 mv 都是 rename。
#
# # 为什么换的时候要先 rename 旧目录成 .prev、再 rename 新目录（而不是 rm -rf 后 mv）
#
# `rm -rf $R/lua && mv TMP lua` 中间有一瞬间 $R/lua 根本不存在：mv 失败就等于内核没了。
# 现在先 `mv lua lua.prev-<ts>`（原子），再 `mv TMP lua`；第二步失败就把 .prev 挪回去。
#
# # lua/ 是**整体替换**的，不是合并
#
# 这一条是语义，不是副作用：包就是内核的全部。所以服务器 lua/ 里手工放进去的**包外文件**
# （自己调过的模块、临时脚本）不会留在原位 —— 它们跟着旧目录一起进了 lua.prev-<ts>，
# 要留就自己从那里拿。别的地方（ui/ 也一样）走的是同一条语义。
set -euo pipefail
R=/home/ubuntu/guruvilu2
# ${1:?} 而不是 $1：没给参数时以前在 set -u 下报 "unbound variable"，看不出要传什么。
PACK=${1:?用法: bash deploy-kernel.sh <内核包 tgz>（在 /home/ubuntu/guruvilu2 下跑）}
[ -f "$PACK" ] || { echo "包不在：$PACK（先上传；$R/lua 没动）"; exit 1; }
# 先钉成绝对路径：下面要 cd 进 $R 做相对路径的活，相对路径的 $PACK 会跟着换基准
# （在别的目录里跑 `bash $R/deploy-kernel.sh b2-lua-45.tgz` 时，包其实在调用者的当前目录）。
PACK="$(cd "$(dirname "$PACK")" && pwd)/$(basename "$PACK")"

STAMP=$(date +%Y%m%d-%H%M%S)
# mktemp -d 失败（$R 写不进去/不存在）时 TMP 会是空串，后面 `tar -C ""` 就解到当前目录 ——
# 所以这里显式失败，并且 TMP 有值时才会被 cleanup 碰。
TMP=""
cleanup() {
  # EXIT trap 里失败会把脚本的退出码改掉（set -e 下更明显）：清不掉也不能改结论。
  [ -n "${TMP:-}" ] || return 0
  [ -d "$TMP" ] || return 0
  rm -rf -- "$TMP" || true
}
trap cleanup EXIT
TMP=$(mktemp -d "$R/.tmp-lua-XXXXXX") || { echo "建不了临时目录（$R 写不进去？$R/lua 没动）"; exit 1; }

tar -xzf "$PACK" -C "$TMP" --strip-components=1 || { echo "解包失败：$R/lua 没动"; exit 1; }

# 阈值故意留低（50）：包的 lua 数随仓库变（早先 74 个，现在 80 个），写死成当前值会让
# 旧包被误拒；这里真正要挡的是空包/半截包。init.lua 必须在内 —— 内核入口就是它。
COUNT=$(find "$TMP" -name '*.lua' -type f | wc -l)
if [ "$COUNT" -lt 50 ]; then
  echo "解出来只有 $COUNT 个 lua，不对，放弃（$R/lua 没动）"
  exit 1
fi
[ -f "$TMP/init.lua" ] || { echo "包里没有 init.lua（顶层不是 lua/？），放弃（$R/lua 没动）"; exit 1; }
echo "  lua 文件数: $COUNT"

# mktemp -d 建出来是 0700：直接换上去就成了只有自己读得到的 lua/，而 systemd 单元里
# User=%i（packs/server-ops/systemd/ngu-conversation@.service）可能是别的账号。
chmod 755 "$TMP"

PREV="$R/lua.prev-$STAMP"
HAVE_PREV=0
if [ -e "$R/lua" ]; then
  mv "$R/lua" "$PREV" || { echo "旧内核挪不开（$R/lua → $PREV），放弃（$R/lua 没动）"; exit 1; }
  HAVE_PREV=1
fi
if ! mv "$TMP" "$R/lua"; then
  if [ "$HAVE_PREV" = 1 ]; then
    mv "$PREV" "$R/lua" && echo "换目录失败，已回退：$R/lua 还是旧内核" \
      || echo "换目录失败，回退也失败！旧内核在 $PREV，手工把它 mv 回 $R/lua"
  else
    echo "换目录失败：$R/lua 原本不存在，没有可回退的"
  fi
  exit 1
fi
# 换完再确认一次入口在：不在就回退，别让服务去跑一个空目录。
if [ ! -f "$R/lua/init.lua" ]; then
  if [ "$HAVE_PREV" = 1 ]; then
    rm -rf -- "$R/lua" && mv "$PREV" "$R/lua" && echo "换完发现没有 init.lua，已回退到旧内核"
  fi
  exit 1
fi

echo "=== 重启 ==="
sudo systemctl restart ngu-serve.service || {
  echo "重启失败 —— 内核已换（旧的在 $PREV），包留着没删：$PACK"
  exit 1
}
sleep 9
STATE=$(systemctl is-active ngu-serve.service || true)
echo "  状态: $STATE"
if [ "$STATE" != "active" ]; then
  echo "入口没起来（$STATE）—— 内核已换（旧的在 $PREV），包留着没删：$PACK"
  exit 1
fi
# curl 灌给 head -c 会拿 SIGPIPE（141）：pipefail 下整条会被算成失败，所以显式吞掉。
curl -s --max-time 8 http://127.0.0.1:8088/api/version | head -c 140 || true
echo
rm -f "$PACK"

# 备份只留最新 3 个（服务器根盘只 ~2GB 余量）。3 = 出问题还能退到前一版、再前一版。
i=0
for old in $(ls -1dt "$R"/lua.prev-* 2>/dev/null || true); do
  i=$((i + 1))
  if [ "$i" -gt 3 ]; then rm -rf -- "$old"; fi
done
