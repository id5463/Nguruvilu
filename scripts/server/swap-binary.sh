#!/bin/bash
# 服务器端：换入口二进制并重启。**不编译**（二进制在本地 WSL 编好上传）。
#
# 用法（在 /home/ubuntu/guruvilu2 下）：bash swap-binary.sh b2-bin-44
# 注意：
#   · 只 systemctl restart 入口 —— 工作进程是 setsid 起的，不跟着死，也不去 kill 它们；
#   · 先确认包在；备份旧二进制，只留最新 3 个（服务器根盘余量只有 ~2GB）。
#
# # 为什么要 sha256 校验，而且要在替换**之前**
#
# 上传是分块续传的（remote-put-resume.py），中途断了会留下一份"大小差不多但内容不全"的
# 文件，而它照样是个文件、照样能 chmod +x。以前这里只 事 后 打印一行 sha256 —— 那是给人
# 看的，不是防护：校验不过的时候旧二进制早已被盖掉了。期望值从哪来：包旁边同名的
# `.sha256`（上传时一起传），或环境变量 NGU_EXPECT_SHA256。两个都没有就只打印、不拦 ——
# "校验"不能靠"必须多传一个文件"这种新要求才成立。
#
# # 为什么先 chmod / 先试跑，再 mv
#
# mv 在同卷上是原子 rename：要么旧的、要么新的，没有"在位但不可执行"的中间态。以前是
# `mv && chmod +x`：mv 成功而 chmod 失败时，新二进制已经在位却跑不起来，脚本只丢一句
# "换二进制失败"。现在 chmod +x 和 `--version` 都作用在**还没上位的**新文件上 —— 跑不起来
# 的二进制根本不会上位。
#
# # 为什么先备份成 ngu.prev-<ts>
#
# `mv NEW ngu` 一覆盖，旧的就没了。留一份才能退回去；只留 3 个，因为根盘只有 ~2GB
# （二进制约 11MB：3 个二进制备份 + 3 个界面备份是留得下的量）。
set -euo pipefail
R=/home/ubuntu/guruvilu2
NEW=${1:?用法: bash swap-binary.sh <上传的二进制>（在 /home/ubuntu/guruvilu2 下跑）}
[ -f "$NEW" ] || { echo "包不在：$NEW（先上传，别空跑）"; exit 1; }
# 先把包钉成绝对路径：下面 cd $R，相对路径的 $NEW 会换基准（在别的目录里调用时找不到）。
NEW="$(cd "$(dirname "$NEW")" && pwd)/$(basename "$NEW")"
[ -f "$R/ngu" ] || { echo "$R/ngu 不存在（没有旧入口可备份）——放弃，别裸换"; exit 1; }
cd "$R" || exit 1

# ---- 校验（都在替换之前，失败时 $R/ngu 一个字节没动）----
GOT=$(sha256sum "$NEW" | cut -c1-64)
EXPECT=${NGU_EXPECT_SHA256:-}
if [ -z "$EXPECT" ] && [ -f "$NEW.sha256" ]; then
  EXPECT=$(cut -c1-64 "$NEW.sha256" | tr -d '[:space:]')
fi
if [ -n "$EXPECT" ]; then
  if [ "$GOT" != "$EXPECT" ]; then
    echo "sha256 对不上：包 $GOT ≠ 期望 $EXPECT —— 上传没传全？放弃（$R/ngu 没动）"
    exit 1
  fi
  echo "  校验 sha256 $GOT 一致"
else
  echo "  sha256 $GOT（没带 .sha256 / NGU_EXPECT_SHA256，只报不拦）"
fi

chmod +x "$NEW" || { echo "chmod +x 失败 ——放弃（$R/ngu 没动）"; exit 1; }
# 试跑 --version（只打印一行、不起服务）：跑不起来的二进制不要让它上位。
if ! "$NEW" --version > "/tmp/ngu-new-version.$$" 2>&1; then
  echo "新二进制 --version 失败："
  tail -3 "/tmp/ngu-new-version.$$" || true
  rm -f "/tmp/ngu-new-version.$$"
  echo "放弃（$R/ngu 没动）"
  exit 1
fi
head -1 "/tmp/ngu-new-version.$$"
rm -f "/tmp/ngu-new-version.$$"

TS=$(date +%Y%m%d-%H%M%S)
PREV="$R/ngu.prev-$TS"
cp -a "$R/ngu" "$PREV" || { echo "备份旧二进制失败（写不进去/盘满？）——放弃（$R/ngu 没动）"; exit 1; }
echo "备份：$PREV"

if ! mv -f "$NEW" "$R/ngu"; then
  echo "换二进制失败 —— 把备份挪回去"
  mv -f "$PREV" "$R/ngu" || echo "回退也失败！旧二进制在 $PREV，手工 mv 回 $R/ngu"
  exit 1
fi
chmod +x "$R/ngu"
sha256sum "$R/ngu"
"$R/ngu" --version | tail -1

echo "=== 重启入口（工作进程不受影响）==="
sudo systemctl restart ngu-serve.service || {
  echo "重启失败 —— 二进制已换（旧的在 $PREV），手工处理：sudo systemctl restart ngu-serve.service"
  exit 1
}
sleep 9
STATE=$(systemctl is-active ngu-serve.service || true)
echo "  状态: $STATE"
if [ "$STATE" != "active" ]; then
  echo "入口没起来（$STATE）—— 二进制已换（旧的在 $PREV），回退：mv $PREV $R/ngu 再 restart"
  exit 1
fi
# curl 灌给 head -c 会拿 SIGPIPE(141)，pipefail 下会被算成失败，所以显式吞掉。
curl -s --max-time 8 http://127.0.0.1:8088/api/version | head -c 140 || true
echo

# ngu.prev-* 只留最新 3 个。
i=0
for old in $(ls -1dt "$R"/ngu.prev-* 2>/dev/null || true); do
  i=$((i + 1))
  if [ "$i" -gt 3 ]; then rm -f -- "$old"; fi
done
echo "=== 进程 ==="
pgrep -af 'guruvilu2/ngu' | sed 's/.*ngu/ngu/' | cut -c1-80 || true
