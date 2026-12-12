# server-ops —— 服务器运维包

**桌面端不需要它。** 里面没有一个字节是桌面会加载的：没有 UI、没有内核模块替换、
没有工具注册。它带的是"服务器才需要"的部署物。

## 为什么它是一个包

多数用户是桌面端，他们不该在自己的程序里背一份 systemd 模板和端口分配逻辑。
需要的东西应该在需要的地方：一台服务器装程序时，**同一步**把它装上（`install.sh`），
所以服务器用户不需要懂"包"这个概念。

## 内容

```
bin/ngu-conversation          起、停、查一个对话的进程；分配端口；记账
systemd/ngu-conversation@.service   模板单元：一个会话一个实例，开机自启可选
install.sh                    服务器一条命令装完（程序 + 本包 + 单元文件）
```

## 机制（与桌面端完全一致）

```
一个对话 = 一个进程：
    ngu --serve 127.0.0.1:<port> --session <id>

桌面端：同一行命令 + 开窗口指向它
服务器：同一行命令 + 浏览器打开那个端口
```

进程**平级**：`setsid` 摘出去，起它的脚本/shell 退出后它还在；谁也不监视谁；
一个挂了不影响别的。记账文件 `~/.nguruvilu/peers.json` 只是"谁在哪个端口"的
便条，不是守护进程、不转发流量、不持有任何对话状态。

## 一个对话只有一份进程

`start` 会先查账本：同一个会话已经有活着的进程就直接复用，不会起第二份
（同一个会话文件被两个进程同时写是要出事的）。

## 常用命令

```bash
# 起一份（端口自动分配）
BIN=~/.nguruvilu/packs/server-ops-1.0.0/bin/ngu-conversation
$BIN start 20261212-062845-37ae6f
$BIN list
$BIN url 20261212-062845-37ae6f      # → http://127.0.0.1:9120/
$BIN stop 20261212-062845-37ae6f
```

## 交给 systemd（可选）

```bash
sudo systemctl enable --now 'ngu-conversation@20261212-062845-37ae6f'
journalctl -u 'ngu-conversation@20261212-062845-37ae6f' -f
```

模板单元里的 `ExecStart` 用的是 `--serve 127.0.0.1:0`（端口 0 = 内核挑一个空闲的，
并写进日志）。要固定端口就把 `:0` 换成具体数字。
