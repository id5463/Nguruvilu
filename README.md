# nguruvilu v2（ngu）

一个**单个 exe 就能跑**的 AI 对话 Agent：Rust 宿主（HTTP、SSE、进程管理、图片压缩）+ Lua 5.5 内核（提示词、工具、模型协议、会话存储）+ 一个小的 React 界面。
不依赖 Node/Electron/Python 运行时；`lua/`、`ui/dist/`、`packs/` 都编进二进制里，拷一个 exe 到别的机器就能用（也可以把 `lua/` 放在 exe 旁边覆盖内嵌的那份）。

- 支持 **OpenAI Chat Completions / OpenAI Responses / Anthropic Messages / Google Gemini** 四种协议，`/models` 清单按 base_url 缓存（`catalog`），模型名不写死。
- **一个对话一个工作进程**（`ngu --serve 127.0.0.1:<port> --session <id>`）：两个对话可以同时跑；只有**发消息**时才起；空闲（无回合、无 SSE 订阅、超过 `worker_idle_secs`）自己退出。
- 状态全是**事件驱动**：`session.start/end` 写/删 `.running` 标记，工作进程变了就 `POST /api/internal/changed` → 入口重推清单并 `host.emit("sessions.changed")` → 壳的 `EventSource` 收到才取列表；没有定时轮询。
- 服务器端 `ngu --serve 0.0.0.0:8088`：壳页 `/`（对话列表 + 每个对话一个 iframe `/c/<id>/`）→ 手机上自动变成「抽屉 + 满屏对话」。
- 工具：`read` `write` `edit` `bash` `read_image`（自动压缩，Rust `image` 做，两端一致）`delegate`（子代理）`mcp` 等。
- 会话是 append-only JSONL：`<home>/sessions/<id>.jsonl`（`header` / `message` 以及 `injection` / `stats` / `compaction` / `prune` 这几类非历史记录），读的时候按体积取尾、合并正在流的草稿（草稿是另一个文件 `sessions/<id>.partial`，不是 jsonl 里的记录）。

## 装包之前先看一眼：包 = 本机可执行代码

一个「包」（`<home>/packs/<名字>-<版本>/`，`ngu pack install` 装进去的东西）不是纯数据的配置，
它是**能被这个程序执行的代码**：包里的 `ui/slot.js`（界面插槽脚本）、`ui/panel.html`（右栏面板）、
`theme.css`，还有它的 `bridge.lua` / 插件 / MCP 服务器 / 技能，都跑在和你自己点开这个应用**同一个
权限**之下 —— 界面那几个文件是**和本 app 同源**送出的，脚本能做的事就等于这个页面能做的事
（读你界面上的会话、拿本机的 key、调 `bash`）。这是有意为之：正因为包是同源的一等公民，
它才能换配色、往消息旁边挂东西、加自己的工具，而不是被关在一个什么都做不到的盒子里。

所以：**装包 = 在本机运行别人写的代码**，没有沙箱能替你把这一步变安全。装之前自己看一遍那个包里
有什么（`ngu.index.json` 声明了什么、`ui/` 里那几段 JS 写了什么、有没有 `mcp` 起的进程），
只装你信得过的来源。本仓库 `packs/` 里自带的包就是可以照着读的样例。

**从网上装（`ngu pack install https://…` / `github:owner/repo[@分支]`）时**：内核那一侧没有一份可信的
期望摘要可以拿来比（清单里的 `sha256` 是**各文件**的、不是归档的；`host.fs.hash` 是 FNV-1a 变更键、
不是能对抗篡改的摘要），所以它**不校验**。但它会在安装输出里**打出这次下载的 sha256**（`pack.install:
<url> 的 sha256 = …` 那一行，装一次一行）：把那一行复制下来，日后要问"我装的这份和公认的是不是同一份"，
至少还有东西可比 —— 只是留痕，不是保证。

## 快速开始

### Windows 桌面

```powershell
# 在仓库根目录：
.\install.ps1            # 装到 %LOCALAPPDATA%\nguruvilu\ngu.exe + 桌面/开始菜单快捷方式（自检 + 校验 sha256）
# 或者双击 安装.cmd / 之后双击 启动.cmd 或桌面图标
```

`install.ps1` **不杀正在运行的进程**：exe 被占用时把旧的改名成 `ngu.old-<yyyyMMdd-HHmmss>.exe`（带时间戳的唯一名：写死的 `ngu.old.exe` 可能正被上一轮的进程占着，挪不进去）——那份进程继续跑着，新 exe 放回原位，下次启动即生效；装完会顺手清掉没人占用的旧备份（`install.ps1:123` 改名、`:172` 清理）。

```powershell
ngu.exe                                  # 窗口模式（自带 HTTP 服务 + 窗口；默认 127.0.0.1:8765）
ngu.exe --serve 0.0.0.0:8088             # 服务器模式（壳 + 工作进程），默认 home=%USERPROFILE%\.nguruvilu
ngu.exe --serve 127.0.0.1:8792 --home D:\ngu-home   # 换端口 / 换 home（--home 在 host/main.rs 里处理，先于内核加载）
ngu.exe --new-session -p "你好" --json   # 命令行跑一轮（事件一行一个 JSON；-p - 从 stdin 读）
ngu.exe routes --refresh                 # 看当前路由 + 拉 /models 清单（写进 <home>/models.json）
ngu.exe doctor                           # 体检：设置文件、key、base_url、连通性，一项一行
ngu.exe --script probe.lua               # 拿内核跑一个 Lua 探针（跳过装配；语法检查/调试）
ngu.exe --version                        # 打印 `ngu 0.1.0 / Lua 5.5 / windows-x86_64`（也有 `version` 子命令，`-v` 同）
ngu.exe --help                           # 打用法表（-h 同）。以前只被 args 收下、没人读 → 掉进开窗口那条路挂住
ngu.exe run "修一下这个 bug"             # 就是 `-p "修一下这个 bug"`（位置参数拼成提示词）
ngu.exe sessions                         # 列会话（id / 条数 / 标记 / 标题；`ngu sessions <词>` 按 id 或标题筛）
ngu.exe stats                            # 只报个数：会话 / 在跑 / 空对话 / 消息 / 包
ngu.exe -p "问一句" --system "你是 X"    # `--system` 直接顶掉拼出来的系统提示词（-p 这条路上也生效）
```

子命令就这几个（`lua/cli/args.lua` 的 `COMMANDS`，**8 个**）：`run` `sessions` `stats` `version` `config` `pack` `routes` `doctor`。
`version` / `sessions` / `stats` / `run` 在 `cli/main.lua` 里**都有分支**了（以前没有：`sessions`/`stats` 会掉到
读 stdin 那条路挂住，`run` 会报"没有问题可答"，`version` 只有 `--version` 旗子能用）。
`ngu` 既没有子命令也没有 `-p` / `--serve` 时开窗口；`-p ""`（或 `-p` 只给 `-` 而 stdin 空）打
`cli.main: 没有问题可答（用 -p 或从 stdin 给）` 并以 2 退出；`run` 不给词时打用法并以 2 退出。
`--serve` 不带值时也报错（`cli.args: --serve 需要一个值`）。`--help` / `-h` 打用法表并以 0 退出
（`--version` / `-v` 也是 0，`version` 子命令同样）。

### 服务器（Linux）

```bash
ngu --serve 0.0.0.0:8088                 # systemd 里就是这一条（见 packs/server-ops）
```

**硬规矩：服务器上不编译** —— 二进制只在本地 WSL 编，服务器只收二进制 / `lua/` / `ui/dist`（见下面「编译与部署」）。

## 目录结构

```
host/            Rust 宿主（34 个 .rs —— 另有 shell.html / console.html 两个页面，共 36 个文件）
  http.rs           HTTP 服务：入口/工作进程共用；/c/<id> 代理、/events SSE、/api/*、静态 dist
  worker.rs         起/找每个对话的工作进程（互斥单实例）、conversation-<id>.log
  registry.rs       工作进程端口登记（内存 + <home>/workers.json，自动清死项）
  forward.rs        把请求字节转发给某个会话的工作进程（只认回环）
  session_read.rs   读会话 + 截断（按体积预算，最近的尾）+ 内联图片占位 + 流式草稿合并
  lua.rs / image.rs / base64.rs / sq.rs / cancel.rs / window.rs / procs.rs / main.rs
  agents.rs / session_fork.rs / assets.rs / lib.rs
  fs/ 6 个     host.fs：list / read / write / hash / unzip
  proc/ 5 个   host.proc：spawn / kill / query / decode
  net/ 6 个    host.net：request / stream / sse / download / proxy
lua/             Lua 5.5 内核（81 个 .lua —— `find lua -name '*.lua' | wc -l`）—— 可放 exe 旁覆盖内嵌版
  cli/             入口（main.lua: serve/window/设置提交/事件循环；run.lua: 跑一轮 / .running 标记）
                   另有 args.lua（命令行表）、config.lua、doctor.lua、pack.lua、routes.lua、render.lua
  agent/           loop.lua（流式、工具调用、草稿落盘）、spawn、renew
  llm/             api/ 四种协议（openai-completions / openai-responses / anthropic-messages /
                   google-generative）、wire.lua、provider.lua / providers.lua、catalog.lua、models、sse、toolcalls
  tools/           read/write/edit/bash/read_image/delegate/…（builtin.lua 注册）、job_tools/jobs、mcp…
  session/         append.lua（append-only + arrange）、list.lua（清单/缓存/空会话规则）、new/read/search
  mcp/ · pack/ · compact/ · skills/ · assembly/ · loader/ · plugin/ · compat/ · serve/ 各自子目录
  settings.lua     设置读取/写入/路由（provider/model/base_url/key 的优先级都在这里）
  message.lua      消息 & 图像规范化（url / detail / file_id / file_data）
ui/              React 界面源码 + 构建产物 dist/
  src/app/App.tsx       对话页（嵌入式 /c/<id>/ 时隐藏侧栏、左右面板收进窄屏规则）
  src/components/       Sidebar / ChatStream / Composer / Settings / Slot …
  src/services/         api / events / sse / slots / packui / branches / clipboard
  dist/                 构建产物（**要进版本**：启动.cmd 依赖它）
packs/           包（server-ops 等），带 assembly.yaml + ngu.index.json，另有 docs/README.md
scripts/         audit.ps1（只读审查：`pwsh -NoProfile -File scripts/audit.ps1`，不发模型请求）·
                 certify.ps1（分节认证：`-Only 程序|服务|替换,前端`，一次一节，每节报耗时）·
                 server/  build-linux.sh（本地 WSL 构建）、swap-binary.sh / deploy-kernel.sh /
                          extract-ui.sh（服务器部署，带校验与防误删）
                 debug/   probe-syntax.lua（当前 81 个 .lua 全 load 的语法探针；数目以它自己报的
                          `checked N files` 为准）、pack-load-probe.lua（包装载探针）、cdp-mobile.js / cdp-shot.js
                 fixtures/（包测试夹具）、desktop/
host/shell.html  服务器壳页（对话列表 + iframe）—— 编进二进制
install.ps1      桌面安装（不杀进程：被占时把旧 exe 改名成 ngu.old-<时间戳>.exe）
package.ps1      打可搬目录：只放 ngu.exe + 启动.cmd + VERSION.txt → portable/（内核与界面已编进 exe）
build.rs         编译期把 lua/ 与 ui/dist/ 打进二进制
```

## 状态文件（`<home>` 默认 `~/.nguruvilu`，Windows `%USERPROFILE%\.nguruvilu`）

```
settings.json            设置（内置默认 37 个键，见 lua/settings.lua 的 DEFAULTS；见下）
credentials.json         按 provider 存 key：{"deepseek":"sk-...",...}（不进 settings.json）
sessions/<id>.jsonl      会话：第一行 header，之后 message 行（append-only；另有 injection / stats /
                         compaction / prune 这几类"证据"记录，重放历史时会被跳过）
sessions/<id>.running    回合在跑：{at, session, pid}（session.start 写，session.end 删）
sessions/<id>.partial    正在流的草稿：{turn, text, thinking, at}（每 ~400 字覆盖写；没有 .running 就不认）
sessions/<id>/settings.json  可选：这个会话自己的覆盖（白名单：route/model/base_url/proxy/reasoning_effort/
                         context_window/max_output_tokens/delivery/packs —— 见 cli/main.lua::SESSION_EDITABLE）
sessions/<id>/installed.json 可选：会话层的包账本（全局层是 <home>/installed.json）
jobs/<id>.log            子代理/后台作业的日志（ngu --json 事件流，一行一个 JSON；<id>.meta + <id>.exit 是登记与退出码）
delegate/index.json      派过哪些子代理（n / id / name / job / task / owner / started_at …）
delegate/<name>.log      改版前留下的旧日志目录（delegate.lua 起子代理前 prune_logs() 只留最近 120 个文件）
peers.tsv                server-ops 包写的登记表：session<TAB>port<TAB>pid（不是内核的 workers.json）
workers.json             会话 → 工作进程端口（死项在查/起时清掉）
models.json              /models 缓存：{base_url: {at, api, items:[{id,name,context,endpoints}]}}
index.sqlite             跨会话检索的索引（`session/search.lua` 建；**派生物**，删掉重扫一遍就补回来，见下）
conversation-<id>.log    工作进程的 stdout/stderr（每次起进程覆盖写）
```

`index.sqlite` 里的每行是 `{session, idx, role, text}`：`text` 里除了 `content` 还拼进
**`reasoning`（思考）** 和 tool_calls 的 `name + arguments` —— 只索正文就只能搜到模型说出口的话，
而"我上次那段推理是怎么想的"正是要搜的地方（实测：只在 reasoning 里的词 0 命中，加进来 1 命中）；
被 compaction/prune 折掉的原文仍然搜得到，因为索引是按 JSONL 原文建的，折叠只发生在 `session.load` 的读出视图里。
两条边界：**`.partial`（正在流的那段草稿）不进索引**（它还不是历史，收尾后才落成消息）；
**索引不是真相**（真相永远是 `sessions/<id>.jsonl`，见 AGENTS 规矩 8）。`files` 表的 freshness key 把
`mtime` 和 `size` 编进同一个整数：只用整秒 mtime 分不出"同一秒里又 append 了一次"（实测第二次 search 报 0 命中）。

设置里常用的键（`lua/settings.lua` 的 `DEFAULTS` 有 37 个；`context_window` / `max_output_tokens` 故意不设默认 —— 不写就不发给厂商）：`model` `base_url` `api_key`（legacy 平铺）· `route = {provider, model, api}` · `providers.<id> = {base_url, api, name}` · `api`（默认协议）· `reasoning_effort` / `extra_body` · `compact_percent` / `compact_keep_recent` / `compact_keep_tokens` · `stream_idle_secs` · `tool_timeout_secs` · `image_auto_compress` `image_compress_over_kb` `image_max_side` `image_jpeg_quality` · `packs` · `proxy` · `max_steps` · `subagent_max_depth` / `subagent_wall_secs` · `llm_retry_times` · `mcp_timeout_secs` / `plugin_timeout_secs` · `job_wait_secs`。另有两个**不在 `DEFAULTS` 里、但真的会被读**的键：`worker_idle_secs`（`cli/main.lua` 直接读 settings.json，默认 900，最小 10）、`delegate_cli`（`tools/delegate.lua` 兜底用）。

路由优先级（都在 `lua/settings.lua::route`，那里是唯一一份）：`model` 是命令行 > 会话覆盖 > 全局 `route` > 遗留平铺键；`base_url`/`api` 是命令行 > `providers[provider]` 声明 > 内置厂商声明（`llm/providers.lua`）> 会话/全局的 `base_url`；key 是命令行 > `credentials[provider]` > 平铺 `api_key`（只有 legacy 才回退）> 环境变量（`NGU_<ID>_API_KEY` / 厂牌 env 兜底）。选了一家之后平铺 `api_key` 不再顶替。

**"有没有 key"的判据要认两条路**（`cli/main.lua::publish_settings`）：`settings.json` 文件那一层的 `api_key`，**以及 `credentials.json`** —— 界面「存 key」写的就是后者（规矩 10 的推荐做法），只扫 settings.json 会让按推荐做法存完 key 的设置页永远显示"还没设置"。回给界面的仍然只有 `has_api_key=true/false` + 一句 `api_key_hint`（凭据那份只报"已配置"，不把值传出去）。

`--system <文本>` 直接顶掉拼出来的系统提示词，**在 `-p` 那条路上也生效**：`cli/main.lua` 调 `cli.run` 时递的是 `system = function() return system_for(get, parsed.flags) end`。只传 `get` 的话 `--system` 会被解析、被接受、然后完全无效（一元模式下）—— 改表达式时别把 `flags` 丢掉。

## 架构要点（踩过的坑都在源码注释里）

1. **入口 与 工作进程**：`--serve` 的那个进程是入口：服务壳页、`/api/sessions` 清单、设置、`/c/<id>` 代理；某个对话要跑回合时入口 `worker::ensure` 起一份 `ngu --serve 127.0.0.1:<port> --session <id>`（`NGU_WORKER=1`，`setsid` 脱离），端口进 `workers.json`。`ensure` 有互斥锁（同一会话只起一份）。
2. **`/c/<id>/…` 代理**：有工作进程 → 字节转发（含 `/events` SSE）；没有 → 只在 `POST …/api/prompt` 时 `ensure`，其余**摘掉 `/c/<id>` 前缀落回入口自己的路由**（页面走 `dist/index.html`、读会话读盘、`/events` 走入口 bus）。因此「打开一个对话」不再派生进程。**这个 id 不存在就 404**（判据是 `sessions/<id>.jsonl` 或 `sessions/<id>/` 目录存在 —— 与内核同一处；以前会回 `index.html` 200，壳里的 iframe 打开一张空界面、前端还对着一个不存在的会话发请求，用户看到的是"点进去是个空白对话"）。路径对上了、**method 不对则 405 + `Allow`**（以前 `DELETE /api/sessions`、`POST /api/version` 都拿到 200，客户端以为动作成功了而服务端什么都没做）。
3. **工作进程空闲退出**：`host.idle_secs()` + `host.sse_clients()`；`main.lua::serve` 循环里（`handle_prompt` 是阻塞的，能走到那里说明没回合在跑）`idle ≥ worker_idle_secs` 且无 SSE 订阅 → `return 0`。入口不退出。测试可用 `NGU_WORKER_IDLE_SECS=10` 覆盖。
4. **事件触发（不轮询）**：`run.lua` 在 `session.start/end` 写/删 `.running` 并 `POST {入口}/api/internal/changed`；入口 HTTP 只置原子脏位 `SESSIONS_DIRTY`；内核循环看到 `host.sessions_dirty()` → `M.publish()` + `host.emit({"ev":"sessions.changed"})`；壳 `EventSource('/events')` 收到才 `fetch('/api/sessions')`。兜底只有入口内核每 ~10 秒与壳 30 秒各一次。
5. **流式草稿**：`agent/loop.lua` 每 ~400 字把 `{turn, text, thinking}` **覆盖写**入 `<id>.partial`（不是 append，避免 O(n²) 撑大 jsonl）；最终 assistant 消息带同一 `turn`；`session_read.rs` 只在 `.running` 在时把草稿合成一条 `streaming:true` 的消息（没有标记的残迹不认）。
6. **连接预算**：HTTP/1.1 每主机 6 条连接；每个 iframe 一条 SSE。壳最多留 6 个 iframe，隐藏的停 SSE（`postMessage {ngu:'hide'|'show'}`），iframe 再显示时重读盘。
7. **手机/窄屏**：壳 ≤760px 变「☰ 对话」抽屉 + 遮罩（aside 是 fixed 覆盖层，`translateX(0)` 而不是 `transform:none`——Chrome 里后者 transition 会卡住）；嵌入页 ≤900px 隐藏两块 fixed 面板（`display:none !important`，它们是 inline style）并把正文两侧走廊收成 10px（正常宽度下走廊来自 `--ngu-pad-left` / `--ngu-pad-right`：面板宽 172 展开 / 34 收起 + 20 间距，`ui/src/app/App.tsx` 的 `EMBEDDED_CSS` 与 `PANEL_W_OPEN` / `PANEL_W_RAIL`）。
8. **日志**：`conversation-<id>.log` 每次起进程覆盖写（`host/worker.rs` 的 `File::create`）；子代理/后台作业的日志现在是 `<home>/jobs/<id>.log`（`ngu --json` 事件流）+ `<id>.meta` / `<id>.exit`，`host/agents.rs` 只读尾段并按子串跳过 `thinking` 事件；改版前留下的 `<home>/delegate/` 目录由 `delegate.lua` 起子代理前 `prune_logs()` 只留最近 120 个文件（`LOG_KEEP = 120`，`jobs/` 的日志不动）。
9. **包技能按对话隔离**：技能清单（系统提示词那一段 + `read_skill`）走 `skills.scan.roots_for({session, mode})`：根 = 用户自己的 `<home>/skills` + **这一段对话允许的包**（和包装载同一套规则：`pack.ledger` 账本 + `pack.scope` 全局/会话停用 + `sessions/<id>/settings.json` 的 `packs` 白名单 + `--packs none`/`--bare` 不给包技能）。实测会话 a 白名单 `["skill-a","demo-ui"]` 模型只看到 `alpha,own-skill`，会话 b 白名单 `["skill-b"]` 只看到 `beta,own-skill`；停用包的技能不再进任何提示词（本机真实 home：停用 14 个包，默认可见技能从 15 个降到 1 个）。

## 编译与部署

### 本地编译（Windows，SSD）

```powershell
$env:CARGO_TARGET_DIR = 'C:\ngu-target'      # 用户环境变量里也设了；target 别放 I: 那块 HDD
cargo build --release --offline              # 无改动 ~7 秒；改 Rust ~50 秒；改 Lua 后要重编（内嵌）
Copy-Item 'C:\ngu-target\release\ngu.exe' ngu.exe -Force
```

### Linux 二进制（WSL，也是 SSD）

```powershell
wsl -d Ubuntu -- bash -lc "bash /mnt/i/guruvilu-v2/scripts/server/build-linux.sh"
# 产物：仓库 tmp/ngu-linux（sha256 前 12 位会打印）
```

### 部署服务器（不杀正在跑的进程）

服务器目录 `/home/ubuntu/guruvilu2`，服务 `ngu-serve.service`（`ngu --serve 0.0.0.0:8088`），home `/home/ubuntu/.nguruvilu`：

```bash
# 1) 上传（远程只收三个包，名字带版本号）
python remote-put-resume.py tmp/ngu-linux     /home/ubuntu/guruvilu2/b2-bin-44
python remote-put-resume.py tmp/lua-pack.tgz  /home/ubuntu/guruvilu2/b2-lua-45.tgz
python remote-put-resume.py tmp/ui-dist.tgz   /home/ubuntu/guruvilu2/b2-ui-46.tgz
# 2) 服务器上执行（这三个脚本仓库里也有一份：scripts/server/）
bash swap-binary.sh b2-bin-44        # 备份旧二进制、换新、systemctl restart 入口（工作进程不动）
bash extract-ui.sh  b2-ui-46.tgz     # 换 ui/dist（先解到临时目录校验，再换）
bash deploy-kernel.sh b2-lua-45.tgz  # 换 lua/（解够 50 个 lua 才动手）并重启
```

- **不要在服务器上编译**；不要在服务器上 `pgrep kill` 工作进程（入口重启不影响它们）。
- 三个脚本都先确认包在/解得出东西才 `rm -rf` 真实目录（以前空跑把 `lua/`、`ui/` 清空过）。
- 服务器根盘只有 ~2GB 余量，旧的 `ngu.prev-*` 备份 `swap-binary.sh` 自动只留最新 3 个（`ls -1t | tail -n +4`）。

上一步的 `remote-put-resume.py` **不在仓库里**（本机的上传小工具，别处找）；`tmp/lua-pack.tgz`（仓库 `tmp/` 有）与 `tmp/ui-dist.tgz`（仓库里没有，自己打：`tar -czf tmp/ui-dist.tgz -C ui dist`）是真有打包来源的两个。上传脚本换别的（scp/rsync）也照样能用，只要服务器上落到 `/home/ubuntu/guruvilu2/` 且名字与下面 `bash ...` 的参数一致。

## 自检 / 调试套路（都是这项目里用过、有数的）

```powershell
# 手机视口（390×844）看布局：debug Chrome + CDP（headless --screenshot 在 SSE 页面会挂）
chrome --remote-debugging-port=9333 --user-data-dir=tmp\cdp --no-first-run about:blank
node scripts\debug\cdp-mobile.js http://111.229.224.168:8088 tmp <会话id>   # Emulation.setDeviceMetricsOverride + captureScreenshot
# /api/sessions 里 running / title / 空会话标题（（新对话 · 还没发消息））；列表刷新只在收到 sessions.changed 之后
# （8792 只是个示例端口：换成你 --serve 起的那个，比如当前的 8088 / 8765）
curl http://127.0.0.1:8792/api/sessions
# 会话读（截断 + 草稿合并在后端）；无 .running 时不会出现幽灵 streaming。把 <id> 换成真会话 id（/api/sessions 里拿）
curl http://127.0.0.1:8792/c/<id>/api/sessions/<id>
# Lua 语法：81 个 .lua 全 load 一遍（输出 `kernel: <目录>` + `checked 81 files, 0 bad`）
ngu --script scripts/debug/probe-syntax.lua
# 包装载探针（用临时 home 试：打印 SUMMARY / packs= / mcp= / tools=）
NGU_HOME=<临时 home> ngu --script scripts/debug/pack-load-probe.lua
```

`scripts/debug/probe-syntax.lua` 的根目录**跟着内核走**，不再写死：`NGU_LUA` → `package.path` 第一段
（宿主解析出来的那个内核目录）→ `./lua`；一个都不含 `init.lua` 就把候选打出来并以 1 退出（检查不到东西
不算成功）。所以 `NGU_LUA=<另一个 lua 目录> ngu --script scripts/debug/probe-syntax.lua` 验的就是那一份；
**有坏文件也退出 1**（`checked N files, M bad` 里 `M>0` → 非 0，别只看"跑完了"）。

## 文档入口

- **本 README** —— 用法、目录、架构要点、状态文件、编译部署、自检
- **`AGENTS.md`** —— 改代码时必须守的规矩（不杀进程、服务器不编译、Lua 5.5 约束、不要做的事）
- **源码注释** —— 每个"为什么"都在注释里（尤其 `host/*.rs`、`lua/cli/*.lua`、`ui/src/app/App.tsx`），改之前先读

开发过程留下的任务提示词（`task-*.md`）、子代理交付记录（`done-*.md`）与内部任务书**不在仓库里**
（那是过程产物，曾混在 `docs/` 里；现在归档在仓库外的归档目录 `I:\guruvilu-archive-*\/`）。

