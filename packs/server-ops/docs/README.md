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
一个挂了不影响别的。记账文件 `~/.nguruvilu/peers.tsv`（一行一个对话：`session<TAB>port<TAB>pid`）
只是"谁在哪个端口"的便条，不是守护进程、不转发流量、不持有任何对话状态。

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

## 公网访问：云安全组要先放行端口范围

这套设计是"一个对话一个端口"，所以云主机的**安全组**必须放行一段端口（例如
`9100-9200`）。主机防火墙（ufw/iptables）通常不用动，实测这台机器上：

```
ufw: inactive
127.0.0.1:9120 → 200
10.0.0.11:9120 → 200      ← 主机层通
公网 :9120     → 连接被丢弃  ← 云安全组没放行
```

**放行方式**（腾讯云控制台）：云服务器 → 安全组 → 入站规则 → 添加 →
协议端口 `TCP:9100-9200` → 来源 `0.0.0.0/0`。

放行之后，`ngu-conversation start <会话>` 写进 `sessions/<id>/endpoint` 的公网地址
就能在手机上直接打开 —— 但那个地址取自 `NGU_PUBLIC_HOST`，默认是 `127.0.0.1`
（不设它，`endpoint` 里写的还是本机地址，手机上打不开）：`NGU_PUBLIC_HOST=1.2.3.4
ngu-conversation start <会话>`。安全提醒：这些端口和 8088 一样**没有鉴权**，谁扫到谁能用——
默认只绑回环（`NGU_BIND:-127.0.0.1`）；要直连这个端口不走后端转发才设 `NGU_BIND=0.0.0.0`，
不想公开就把安全组范围收窄到自己的出口 IP。

## 端口从哪来

`ngu-conversation` 从 9120 往上找第一个没人监听、也没在登记表里的端口（到 9299 为止）。
想固定端口就显式给：`ngu-conversation start <会话> 9150`。

## 安装脚本（`install.sh`）

```bash
bash install.sh                                          # 默认：~/guruvilu2 + ~/.nguruvilu
NGU_HOME=/x/.nguruvilu NGU_PREFIX=/x/guruvilu2 bash install.sh   # 换位置（脚本不猜用户名）
curl -fsSL <地址>/install.sh | bash                       # 管道用法也行（要 NGU_SRC 指仓库位置）
```

- 装两次不坏：打包用 `ngu pack install`（同版本就地覆盖）；程序二进制已存在就跳过；
  目录拷贝先落临时目录再换名，空了就放弃、不会把现有的 `lua/`、`ui/` 清空。
- 没有写 `/etc/systemd/system` 的权限（也没有可用的 sudo）时它**跳过并打印手工命令**，
  不报错退出；装到测试目录（`NGU_SYSTEMD_DIR`）时不叫 `systemctl daemon-reload`。
- `NGU_SYSTEMD_DIR` 只给测试用，默认 `/etc/systemd/system`。

## 排查

出问题时的排查口：`ngu-conversation list`（`peers.tsv` 里每行是 `运行中` 还是 `已死`）、
`ngu-conversation url <会话>`、`ngu-conversation exe`（它到底挑了哪个 ngu —— PATH 里的
v1 排在最后才会用，而且用错时会打一行警告）、日志在 `~/.nguruvilu/conversation-<会话>.log`。
