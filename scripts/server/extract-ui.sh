#!/bin/bash
# 服务器端：换界面 ui/dist（静态文件，不重启服务）。**不编译**。
#
# 用法（在 /home/ubuntu/guruvilu2 下）：bash extract-ui.sh b2-ui-46.tgz
# 先解到临时目录、确认有 dist/index.html 再换 —— 以前是"rm -rf $R/ui 再解包"，
# 包缺失/损坏时会把界面目录清空（踩过一次），所以改成这个顺序。
set -u
R=/home/ubuntu/guruvilu2
PACK=$1
[ -f "$PACK" ] || { echo "包不在：$PACK（先上传；ui 没动）"; exit 1; }

TMP=$(mktemp -d)
tar -xzf "$PACK" -C "$TMP" || { echo "解包失败：ui 没动"; rm -rf "$TMP"; exit 1; }
[ -f "$TMP/dist/index.html" ] || { echo "包里没有 dist/index.html，放弃（ui 没动）"; rm -rf "$TMP"; exit 1; }

rm -rf "$R/ui" && mkdir -p "$R/ui" && mv "$TMP/dist" "$R/ui/dist" || { echo "换 ui 失败"; rm -rf "$TMP"; exit 1; }
NEW=$(ls "$R/ui/dist/assets" | grep -E '\.js$' | head -1)
echo "  bundle: $NEW"
echo "  页面里的 bundle: $(curl -s --max-time 8 http://127.0.0.1:8088/ | grep -o 'assets/index-[^"]*\.js' | head -1)"
curl -s --max-time 8 -o /dev/null -w "  直接取新文件 http=%{http_code}\n" "http://127.0.0.1:8088/assets/$NEW"
rm -rf "$TMP" "$PACK"
