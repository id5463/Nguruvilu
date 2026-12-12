#!/bin/bash
# 服务器一条命令装完：ngu + 这个包。
#
#   curl -fsSL <你放这个脚本的地方>/install.sh | bash
#
# 做三件事，顺序不能换：
#   1. 装程序（ngu 二进制放到 ~/guruvilu2/ngu，界面与内核放它旁边）
#   2. 装本包（packs/server-ops 拷进 ~/.nguruvilu/packs/ 并在账本里登记）
#   3. systemd：装模板单元、daemon-reload（**不** enable 任何实例——每个对话
#      由你自己开，不由安装器猜）
set -euo pipefail

HOME_DIR="${NGU_HOME:-$HOME/.nguruvilu}"
PREFIX="${NGU_PREFIX:-$HOME/guruvilu2}"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

say() { printf '\033[1;36m==>\033[0m %s\n' "$*"; }

say "1/3 装程序到 $PREFIX"
mkdir -p "$PREFIX"
if [ -x "$PREFIX/ngu" ]; then
  say "    已存在，跳过（升级用 deploy.sh）"
else
  if [ -f "$HERE/ngu" ]; then
    cp "$HERE/ngu" "$PREFIX/ngu"
    chmod +x "$PREFIX/ngu"
  else
    say "    ★ 这里需要 ngu 二进制：把它放在 $HERE/ngu，或者先手工放到 $PREFIX/ngu"
  fi
fi
# 界面与内核是**目录**：放上去就生效，改它们不用重编二进制
for part in lua ui; do
  if [ -d "$HERE/$part" ]; then
    rm -rf "$PREFIX/$part"
    cp -r "$HERE/$part" "$PREFIX/$part"
    say "    $part → $PREFIX/$part"
  fi
done

say "2/3 装 server-ops 包"
mkdir -p "$HOME_DIR/packs"
rm -rf "$HOME_DIR/packs/server-ops-1.0.0"
cp -r "$HERE/packs/server-ops" "$HOME_DIR/packs/server-ops-1.0.0"
chmod +x "$HOME_DIR/packs/server-ops-1.0.0/bin/"*
if [ -x "$PREFIX/ngu" ]; then
  "$PREFIX/ngu" pack install "$HOME_DIR/packs/server-ops-1.0.0" > /dev/null 2>&1 || true
  "$PREFIX/ngu" pack enable server-ops > /dev/null 2>&1 || true
fi
say "    包在 $HOME_DIR/packs/server-ops-1.0.0"

say "3/3 systemd 模板"
if [ -w /etc/systemd/system ] || sudo -n true 2>/dev/null; then
  sudo cp "$HERE/packs/server-ops/systemd/ngu-conversation@.service" /etc/systemd/system/
  sudo systemctl daemon-reload
  say "    已安装 ngu-conversation@.service（没有 enable 任何实例）"
else
  say "    没有 sudo，跳过。手工：cp systemd/ngu-conversation@.service /etc/systemd/system/"
fi

cat <<EOF

装完了。用法（一个对话一个进程）：

  $PREFIX/ngu --serve 127.0.0.1:0 --session <会话id>     # 前台跑一份看日志
  $HOME_DIR/packs/server-ops-1.0.0/bin/ngu-conversation start <会话id>   # 后台起一份
  $HOME_DIR/packs/server-ops-1.0.0/bin/ngu-conversation list             # 谁在哪个端口
  sudo systemctl enable --now 'ngu-conversation@<会话id>'                # 交给 systemd

桌面端不需要这个包，也不需要这个脚本。

一个对话一个端口 = 要动云安全组：入站放行 TCP 9100-9200（腾讯云控制台）。
主机防火墙通常不用动；不放行的话，只能在服务器本机访问那些端口。
EOF
