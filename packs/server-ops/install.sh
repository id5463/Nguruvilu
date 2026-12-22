#!/bin/bash
# 服务器一条命令装完：ngu + 这个包。
#
#   curl -fsSL <你放这个脚本的地方>/install.sh | bash
#   NGU_HOME=/x/h NGU_PREFIX=/x/p bash install.sh      # 非默认位置（脚本不猜用户名）
#
# 必须用 **bash** 跑（下面用了 `set -o pipefail` 和 `BASH_SOURCE`），不能用 `sh`：
# `sh install.sh` 在 dash 上会掉进"pipefail 不认"的分支。
#
# 做三件事，顺序不能换：
#   1. 装程序（ngu 二进制放到 $NGU_PREFIX/ngu，界面与内核放它旁边）
#   2. 装本包（先用 `ngu pack install` 让账本记住它；没有 ngu 二进制才退化成手工拷）
#   3. systemd：装模板单元、daemon-reload（**不** enable 任何实例——每个对话
#      由你自己开，不由安装器猜）。没有 sudo 或没有 systemd 就说明手工怎么做，不报错退出。
set -euo pipefail

HOME_DIR="${NGU_HOME:-$HOME/.nguruvilu}"
PREFIX="${NGU_PREFIX:-$HOME/guruvilu2}"
# 以下四个环境变量都是**部署用的开关，不是测试钩子**，不设时一律走生产默认值：
#   NGU_HOME       默认 ~/.nguruvilu       （会话/包/账本所在的家目录）
#   NGU_PREFIX     默认 ~/guruvilu2        （ngu 二进制 + lua/ + ui/dist 装哪）
#   NGU_SYSTEMD_DIR 默认 /etc/systemd/system（单元文件装哪；沙箱里指向临时目录才不会写系统）
#   NGU_SRC        只在 `curl … | bash`（管道）时有用：仓库位置，默认 $PWD
# 这里**不再**有 NGU_PACK_SRC / NGU_APP_SRC 两个覆盖：它们会插在默认候选**前面**，
# 设错一个就把 lua/ 从别的树拷进 $PREFIX（或者装错包），而它们能做的事
# `NGU_SRC` + 目录布局已经能做 —— 两个来源不明的候选只会让人分不清到底装了哪份。
SYSTEMD_DIR="${NGU_SYSTEMD_DIR:-/etc/systemd/system}"

say() { printf '\033[1;36m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m!!!\033[0m %s\n' "$*" >&2; }

# 脚本自己的目录 —— `curl … | bash` 时没有 `BASH_SOURCE`，`set -u` 下直接读它会
# 炸（实测 `BASH_SOURCE[0]: unbound variable`，而管道正是脚本顶上写的用法）。
# 管道里拿不到脚本位置，就用 `NGU_SRC` 指一个，否则当作"就地（当前目录）"。
if [ -n "${BASH_SOURCE[0]:-}" ]; then
  HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
else
  HERE="$(cd "${NGU_SRC:-$PWD}" && pwd)"
  say "脚本是从管道喂进来的，按 $HERE 当仓库位置（可用 NGU_SRC 指定）"
fi

# 找哪个目录像包 / 像仓库根。不写死相对层数：脚本既可能单独跑（在 packs/server-ops 里），
# 也可能从仓库根跑（`packs/server-ops/install.sh`），两种都要找到。
find_root() {
  local marker="$1"; shift
  local candidate
  for candidate in "$@"; do
    [ -n "$candidate" ] || continue
    [ -d "$candidate" ] || continue
    if [ -e "$candidate/$marker" ]; then
      (cd "$candidate" && pwd)
      return 0
    fi
  done
  return 1
}

# 包在哪、仓库根在哪：按目录布局推，不再有 `NGU_PACK_SRC` / `NGU_APP_SRC` 两个覆盖
# （见上面的说明）—— 脚本在 packs/server-ops 里跑，或从仓库根 `bash packs/server-ops/install.sh`，两条都找得到。
PACK_SRC="$(find_root ngu.index.json "$HERE/packs/server-ops" "$HERE" || true)"
APP_SRC="$(find_root lua "$HERE" "$HERE/../.." "$HERE/.." || true)"
if [ -z "$PACK_SRC" ]; then
  warn "找不到这个包（要在 packs/server-ops 里，或 ngu.index.json 在 $HERE）"
  exit 1
fi

# 目录拷贝：先落到临时目录再换名进去。
#
# 为什么不 `rm -rf 目标; cp -r`：那条路在"源目录其实没东西/复制到一半失败"时
# 会留下一个空目录或半份内核（AGENTS 规矩 3：部署脚本空跑把 lua/ 清过）。
copy_dir() {
  local src="$1" dst="$2" tmp
  [ -d "$src" ] || return 0
  mkdir -p "$(dirname "$dst")"
  # 源与目标同一个目录（在安装位里又跑一遍 install.sh）：跳过，否则下面会把自己删掉。
  if [ "$(cd "$src" && pwd)" = "$(cd "$dst" 2>/dev/null && pwd || true)" ]; then
    say "    $(basename "$dst") 就是源目录，跳过"
    return 0
  fi
  tmp="$dst.new.$$"
  rm -rf "$tmp"
  cp -R "$src" "$tmp"
  if [ -z "$(ls -A "$tmp" 2>/dev/null || true)" ]; then
    rm -rf "$tmp"
    return 1
  fi
  rm -rf "$dst"
  mv "$tmp" "$dst"
}

say "1/3 装程序到 $PREFIX"
mkdir -p "$PREFIX"
if [ -x "$PREFIX/ngu" ]; then
  say "    已存在，跳过（升级用 scripts/server/swap-binary.sh）"
else
  copied=""
  for name in ngu ngu.exe; do
    if [ -n "$APP_SRC" ] && [ -f "$APP_SRC/$name" ]; then
      cp "$APP_SRC/$name" "$PREFIX/ngu"
      chmod +x "$PREFIX/ngu"
      copied=1
      say "    $name → $PREFIX/ngu"
      break
    fi
  done
  if [ -z "$copied" ]; then
    warn "这里需要 ngu 二进制：把它放到 $PREFIX/ngu，或者先本机构建后再跑一遍"
  fi
fi

# 界面与内核是**目录**：放上去就生效，改它们不用重编二进制。
#
# 界面**只拷 `ui/dist`**：exe 找的是 `<exe 目录>/ui/dist/index.html`（host/lua.rs 的三级
# 回退），而 `ui/` 里还有 src/ 和 69MB 的 node_modules —— 服务器上一个都不需要。
# 以前整份 `ui/` 拷过去：69MB 走 HDD 慢，还把一台服务的盘塞满源码。
for part in lua; do
  if [ -n "$APP_SRC" ] && [ -d "$APP_SRC/$part" ]; then
    copy_dir "$APP_SRC/$part" "$PREFIX/$part"
    say "    $part → $PREFIX/$part"
  fi
done
if [ -n "$APP_SRC" ] && [ -d "$APP_SRC/ui/dist" ]; then
  copy_dir "$APP_SRC/ui/dist" "$PREFIX/ui/dist"
  say "    ui/dist → $PREFIX/ui/dist"
fi

say "2/3 装 server-ops 包"
mkdir -p "$HOME_DIR/packs"
# 包名/版本从清单里读，不写死：账本和 `pack install` 都按 `<name>-<version>` 认目录，
# 以后改版本号这里不用跟着改。
PACK_NAME="$(sed -n 's/.*"name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$PACK_SRC/ngu.index.json" | head -1)"
PACK_VERSION="$(sed -n 's/.*"versionI[d]"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$PACK_SRC/ngu.index.json" | head -1)"
[ -n "$PACK_NAME" ] || PACK_NAME="server-ops"
[ -n "$PACK_VERSION" ] || PACK_VERSION="0.0.0"
PACK_DEST="$HOME_DIR/packs/${PACK_NAME}-${PACK_VERSION}"

if [ -x "$PREFIX/ngu" ]; then
  # 交给 `ngu pack install`：它自己算目标目录、拷文件、写账本 —— 自己再拷一遍
  # 等于让账本记的和盘上的目录来源不同（重装会"就地覆盖"自己）。
  if pack_out="$("$PREFIX/ngu" pack install "$PACK_SRC" --scope global 2>&1)"; then
    say "    已登记：$pack_out"
  else
    pack_out="$("$PREFIX/ngu" pack install "$PACK_SRC" --scope global 2>&1 || true)"
    warn "    ngu pack install 失败：$pack_out"
    copy_dir "$PACK_SRC" "$PACK_DEST"
    say "    已手工拷到 $PACK_DEST（账本里没有它）"
  fi
else
  copy_dir "$PACK_SRC" "$PACK_DEST"
  say "    已拷到 $PACK_DEST（还没有 ngu 二进制，账本没登记）"
fi
# 可执行位：zip/文本拷贝都会丢它（pack.install 按文本写），装的每一步都得补回来。
if [ -d "$PACK_DEST/bin" ]; then
  for tool in "$PACK_DEST"/bin/*; do
    [ -f "$tool" ] && chmod +x "$tool"
  done
fi

say "3/3 systemd 模板"
UNIT="$PACK_SRC/systemd/ngu-conversation@.service"
if [ ! -f "$UNIT" ]; then
  warn "    包里没有 systemd/ngu-conversation@.service，跳过"
elif [ ! -d "$SYSTEMD_DIR" ]; then
  say "    $SYSTEMD_DIR 不存在（没有 systemd），跳过"
  say "    手工装：sudo install -m 644 '$UNIT' /etc/systemd/system/"
else
  # 装单元文件要写权限。两种来源：自己就能写（root / 测试用的假目录），或者 sudo 已缓存。
  install_unit=""
  if [ -w "$SYSTEMD_DIR" ]; then
    install_unit="plain"
  elif command -v sudo >/dev/null 2>&1 && sudo -n true 2>/dev/null; then
    install_unit="sudo"
  fi
  if [ -n "$install_unit" ]; then
    if [ "$install_unit" = "plain" ]; then
      install -m 644 "$UNIT" "$SYSTEMD_DIR/"
    else
      sudo install -m 644 "$UNIT" "$SYSTEMD_DIR/"
    fi
    say "    已安装 ngu-conversation@.service 到 $SYSTEMD_DIR（没有 enable 任何实例）"
    # daemon-reload 只对真实的 systemd 目录有意义；测试目录/没有 systemctl 就别叫。
    if [ "$SYSTEMD_DIR" = "/etc/systemd/system" ] && command -v systemctl >/dev/null 2>&1; then
      if [ "$install_unit" = "plain" ]; then systemctl daemon-reload; else sudo systemctl daemon-reload; fi
    fi
  else
    warn "    没有写 $SYSTEMD_DIR 的权限（也没有可用的 sudo），跳过 —— 不报错退出"
    say "    手工装：sudo install -m 644 '$UNIT' /etc/systemd/system/ && sudo systemctl daemon-reload"
  fi
fi

cat <<EOF

装完了。用法（一个对话一个进程）：

  $PREFIX/ngu --serve 127.0.0.1:0 --session <会话id>       # 前台跑一份看日志
  $PACK_DEST/bin/ngu-conversation start <会话id>           # 后台起一份
  $PACK_DEST/bin/ngu-conversation list                     # 谁在哪个端口
  sudo systemctl enable --now 'ngu-conversation@<会话id>'  # 交给 systemd

记账文件：$HOME_DIR/peers.tsv（会话<TAB>端口<TAB>pid）。
桌面端不需要这个包，也不需要这个脚本。

一个对话一个端口 = 要动云安全组：入站放行 TCP 9100-9200（腾讯云控制台）。
主机防火墙通常不用动；不放行的话，只能在服务器本机访问那些端口。
EOF
