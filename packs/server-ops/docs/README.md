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

单元文件的键位用 systemd 自己的 `systemd-analyze verify` 验过（systemd 259，WSL）：
`LogRateLimitIntervalSec/Burst` 确实必须在 `[Service]`（挪进 `[Unit]` 会报
`Unknown key … ignoring`）；`User=%i` 展开成会话 id 后 systemd 会报
`… does not match strict user/group name rules`，所以那一行不能有。**verify 只证语法和键位**：
它证不了这套单元真被 enable 过、真跑起来过（本机没有 systemd 当 PID1）—— 那步要在服务器上
`systemctl daemon-reload && systemctl enable --now 'ngu-conversation@<id>'` 才算数。
`ExecStart` 那一行的地址写法（`127.0.0.1:0`）单独用仓库里的 Linux 二进制验过：
`ngu --serve 127.0.0.1:0 --session <id>` 会绑上一个空闲端口并打印 `服务在 http://127.0.0.1:<port>/`。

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
ngu-conversation start <会话>`。

**那个 `endpoint` 文件只是写给人/别的脚本看的**：v2 的入口判端口不看它（`host/registry.rs`
的登记簿 + `workers.json`，以及本包的 `peers.tsv`；`host/procs.rs::prune` 只把它当遗留垃圾清掉）。
真正决定"这个对话的进程在哪个端口"的是 `peers.tsv`（`url` / `list` 读它），停的时候
`ngu-conversation stop <会话>` 会把 `endpoint` 一起删掉。

安全提醒：这些端口和 8088 一样**没有鉴权**，谁扫到谁能用——
默认只绑回环（`NGU_BIND:-127.0.0.1`）；要直连这个端口不走后端转发才设 `NGU_BIND=0.0.0.0`，
不想公开就把安全组范围收窄到自己的出口 IP。

## 端口从哪来

`ngu-conversation` 从 9120 往上找第一个没人监听、也没在登记表里的端口（到 9299 为止）。
想固定端口就显式给：`ngu-conversation start <会话> 9150`。

## 安装脚本（`install.sh`）

```bash
bash install.sh                                          # 默认：~/guruvilu2 + ~/.nguruvilu
NGU_HOME=/x/.nguruvilu NGU_PREFIX=/x/guruvilu2 bash install.sh   # 换位置（脚本不猜用户名）
bash packs/server-ops/install.sh                         # 从仓库根跑也行（两种目录布局都找得到）
curl -fsSL <地址>/install.sh | bash                       # 管道用法也行（要 NGU_SRC 指仓库位置）
```

**这四个环境变量都不设就是生产默认值**（脚本按仓库布局自己找包和内核，不猜用户名）：

| 变量 | 默认 | 干什么 |
|---|---|---|
| `NGU_HOME` | `~/.nguruvilu` | 会话/包/账本（`peers.tsv`）所在的家目录 |
| `NGU_PREFIX` | `~/guruvilu2` | `ngu` 二进制 + `lua/` + `ui/dist` 装哪 |
| `NGU_SYSTEMD_DIR` | `/etc/systemd/system` | 单元文件装哪 —— 指向临时目录才**不会**写系统、也不叫 `daemon-reload`（沙箱用的就是它） |
| `NGU_SRC` | `$PWD` | 只在 `curl -fsSL … \| bash`（管道）时有用：拿不到脚本位置，用仓库位置顶上（设成仓库根） |

- 装两次不坏：打包用 `ngu pack install`（同版本就地覆盖）；程序二进制已存在就跳过；
  目录拷贝先落临时目录再换名，空了就放弃、不会把现有的 `lua/`、`ui/` 清空。
- 装的东西：`lua/` 整份，界面**只装 `ui/dist`**（exe 找 `<exe 目录>/ui/dist/index.html`；
  `ui/` 里的 `src/` 和 69MB `node_modules` 服务器上一个都不需要）。
- 没有写 `/etc/systemd/system` 的权限（也没有可用的 sudo）时它**跳过并打印手工命令**，
  不报错退出。
- 以前这里有 `NGU_PACK_SRC` / `NGU_APP_SRC` 两个覆盖，**已经删掉**：它们插在默认候选前面，
  设错一个就把别的树的 `lua/` 拷进 `$PREFIX`，而 `NGU_SRC` + 目录布局已经能做同一件事。

## 排查

出问题时的排查口：`ngu-conversation list`（`peers.tsv` 里每行是 `运行中` 还是 `已死`）、
`ngu-conversation url <会话>`、`ngu-conversation exe`（它到底挑了哪个 ngu —— PATH 里的
v1 排在最后才会用，而且用错时会打一行警告）、日志在 `~/.nguruvilu/conversation-<会话>.log`。

`ngu-conversation selftest`：把"哪个端口被占着"那段判读（精确匹配 / `:9120` 也会匹配 `:91200`
这种子串陷阱 / IPv6 / 没有 `ss` 时当作没人用 / 挑端口）喂假输入跑一遍 —— 这段只有真 Linux
才跑得到真 `ss`，所以把可测的路留在 selftest 里。改端口那段就顺手跑一次。
不需要装好 ngu 二进制也能跑（`selftest` / `list` / `url` / `stop` 都不解析 ngu 在哪）。

日志涨到 **8MB 以上**就在下次 `start` 时挪成 `conversation-<会话>.log.1`（只留一份历史；
正好 8MB 不挪，`> 8388608` 才挪）。会话还在跑时 `start` 只报"已在运行"，不碰日志。
用 systemd 起的那份日志在 journald 里（`journalctl -u 'ngu-conversation@<id>'`），不走这个文件。
