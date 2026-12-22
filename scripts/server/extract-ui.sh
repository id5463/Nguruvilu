#!/bin/bash
# 服务器端：换界面 ui/dist（静态文件，不重启服务）。**不编译**。
#
# 用法（在 /home/ubuntu/guruvilu2 下）：bash extract-ui.sh b2-ui-46.tgz
#
# # 为什么是"先解到临时目录、确认有 dist/index.html 再换"
#
# 以前这里是"rm -rf $R/ui 再解包"：包缺失/损坏时会把界面目录清空（踩过一次），所以
# 顺序反过来了。校验不止"有没有 index.html"一条 —— 还要求 **assets/ 里有 .js**，否则
# 首页能开但脚本 404，看起来像"界面坏了"而不是"包坏了"。有 sha 清单就再对 sha。
#
# # 为什么是"先 rename 旧目录成 .prev、再 rename 新目录"
#
# 换目录靠 mv，同一文件系统内才是原子 rename：临时目录建在 $R 里，两步 mv 都是 rename。
# 先 `mv ui ui.prev-<ts>` 再 `mv TMP ui`，第二步失败就把 .prev 挪回去 —— 任何一步挂掉，
# $R/ui 要么还是旧的、要么是新的，不会"不存在"。
#
# 备份只留最新 3 个（和 swap-binary.sh 的 ngu.prev-* 同一条理由：服务器盘只有 ~2GB）。
set -euo pipefail
R=/home/ubuntu/guruvilu2
PACK=${1:?用法: bash extract-ui.sh <界面包 tgz>（在 /home/ubuntu/guruvilu2 下跑）}
[ -f "$PACK" ] || { echo "包不在：$PACK（先上传；ui 没动）"; exit 1; }
# 先在调用者那边钉成绝对路径，再 cd 进 $R：不然相对路径的 $PACK 会换基准。
PACK="$(cd "$(dirname "$PACK")" && pwd)/$(basename "$PACK")"

STAMP=$(date +%Y%m%d-%H%M%S)
# TMP 建在 $R 里才有原子 mv；mktemp 失败时 TMP 为空串，绝不能让 `tar -C ""` 解到当前目录。
TMP=""
cleanup() {
  # EXIT trap 里失败会把脚本的退出码改掉（set -e 下更明显）：清不掉也不能改结论。
  [ -n "${TMP:-}" ] || return 0
  [ -d "$TMP" ] || return 0
  rm -rf -- "$TMP" || true
}
trap cleanup EXIT
TMP=$(mktemp -d "$R/.tmp-ui-XXXXXX") || { echo "建不了临时目录（$R 写不进去？ui 没动）"; exit 1; }

tar -xzf "$PACK" -C "$TMP" || { echo "解包失败：ui 没动"; exit 1; }
[ -f "$TMP/dist/index.html" ] || { echo "包里没有 dist/index.html，放弃（ui 没动）"; exit 1; }

# assets/ 里必须有 .js：只有 index.html 的包（半截包、只带了 html 的包）上去以后首页
# 白给（脚本 404），那时看到的现象是"界面坏了"，其实包就是坏的。
JS_COUNT=$(find "$TMP/dist" -type f -name '*.js' | wc -l)
if [ "$JS_COUNT" -lt 1 ]; then
  echo "包里的 dist/ 一个 .js 都没有，放弃（ui 没动）"
  exit 1
fi
# 包如果自带 sha256 清单（sha256sum -c 格式），就对一遍。没带就只靠上面的结构校验。
# 这里**不是**让包必须带清单 —— 加"必须带"是加新参数/新要求，会挡住现有的打包流程。
if [ -f "$TMP/sha256.txt" ]; then
  echo "  校验 sha256.txt:"
  ( cd "$TMP" && sha256sum -c sha256.txt --ignore-missing ) || { echo "sha256 对不上，放弃（ui 没动）"; exit 1; }
fi
echo "  dist 里文件数: $(find "$TMP/dist" -type f | wc -l)（.js $JS_COUNT 个）"

# 换上去的那个目录里**只有 dist/**（旧脚本是 `mkdir -p $R/ui && mv $TMP/dist $R/ui/dist`，
# 包里别的顶层文件——比如校验用的 sha256.txt——从来不会进 $R/ui）。所以先在临时目录里
# 拼出"只有 dist 的 ui 目录"，再把**它** rename 过去：语义不变，rename 仍然是一次原子动作。
mkdir "$TMP/.ui" && mv "$TMP/dist" "$TMP/.ui/dist" || { echo "拼不出 ui 目录（$R/ui 没动）"; exit 1; }
chmod 755 "$TMP/.ui" "$TMP/.ui/dist"

PREV="$R/ui.prev-$STAMP"
HAVE_PREV=0
if [ -e "$R/ui" ]; then
  mv "$R/ui" "$PREV" || { echo "旧界面挪不开（$R/ui → $PREV），放弃（ui 没动）"; exit 1; }
  HAVE_PREV=1
fi
if ! mv "$TMP/.ui" "$R/ui"; then
  if [ "$HAVE_PREV" = 1 ]; then
    mv "$PREV" "$R/ui" && echo "换 ui 失败，已回退：$R/ui 还是旧的" \
      || echo "换 ui 失败，回退也失败！旧界面在 $PREV，手工把它 mv 回 $R/ui"
  else
    echo "换 ui 失败：$R/ui 原本不存在，没有可回退的"
  fi
  exit 1
fi
# 换完确认入口页在：不在就回退，别让服务去读一个空目录。
if [ ! -f "$R/ui/dist/index.html" ]; then
  if [ "$HAVE_PREV" = 1 ]; then
    rm -rf -- "$R/ui" && mv "$PREV" "$R/ui" && echo "换完发现没有 dist/index.html，已回退"
  fi
  exit 1
fi

# 公布新 bundle 名，然后拿它去对线上首页引用的是不是同一个 —— 不一致说明服务还在给
# 旧文件（页面缓存 / 没换成功），这行数字就是判据。
NEW=$(ls "$R/ui/dist/assets" | grep -E '\.js$' | head -1 || true)
echo "  bundle: $NEW"
if [ -n "$NEW" ]; then
  echo "  页面里的 bundle: $(curl -s --max-time 8 http://127.0.0.1:8088/ | grep -o 'assets/index-[^"]*\.js' | head -1 || true)"
  curl -s --max-time 8 -o /dev/null -w "  直接取新文件 http=%{http_code}\n" "http://127.0.0.1:8088/assets/$NEW" || true
fi

rm -f "$PACK"

# 备份只留最新 3 个（ui.prev-* 与旧 ui/ 一样大，不清理几天就把根盘吃满）。
i=0
for old in $(ls -1dt "$R"/ui.prev-* 2>/dev/null || true); do
  i=$((i + 1))
  if [ "$i" -gt 3 ]; then rm -rf -- "$old"; fi
done
