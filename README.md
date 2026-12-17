# nguruvilu v2（ngu）

一个**单个 exe 就能跑**的 AI 对话 Agent：Rust 宿主（HTTP、SSE、进程管理、图片压缩）+ Lua 5.5 内核（提示词、工具、模型协议、会话存储）+ 一个小的 React 界面。
不依赖 Node/Electron/Python 运行时；`lua/`、`ui/dist/`、`packs/` 都编进二进制里，拷一个 exe 到别的机器就能用（也可以把 `lua/` 放在 exe 旁边覆盖内嵌的那份）。

- 支持 **OpenAI Chat Completions / OpenAI Responses / Anthropic Messages / Google Gemini** 四种协议，`/models` 清单按 base_url 缓存（`catalog`），模型名不写死。
- **一个对话一个工作进程**（`ngu --serve 127.0.0.1:<port> --session <id>`）：两个对话可以同时跑；只有**发消息**时才起；空闲（无回合、无 SSE 订阅、超过 `worker_idle_secs`）自己退出。
- 状态全是**事件驱动**：`session.start/end` 写/删 `.running` 标记，工作进程变了就 `POST /api/internal/changed` → 入口重推清单并 `host.emit("sessions.changed")` → 壳的 `EventSource` 收到才取列表；没有定时轮询。
- 服务器端 `ngu --serve 0.0.0.0:8088`：壳页 `/`（对话列表 + 每个对话一个 iframe `/c/<id>/`）→ 手机上自动变成「抽屉 + 满屏对话」。
- 工具：`read` `write` `edit` `bash` `read_image`（自动压缩，Rust `image` 做，两端一致）`delegate`（子代理）`mcp` 等。
- 会话是 append-only JSONL：`<home>/sessions/<id>.jsonl`（`header` / `message` / `partial`），读的时候按体积取尾、合并正在流的草稿。

## 快速开始

### Windows 桌面

```powershell
# 在仓库根目录：
.\install.ps1            # 装到 %LOCALAPPDATA%\nguruvilu\ngu.exe + 桌面/开始菜单快捷方式（自检 + 校验 sha256）
# 或者双击 安装.cmd / 之后双击 启动.cmd 或桌面图标
```

`install.ps1` **不杀正在运行的进程**：exe 被占用时把旧的改名为 `ngu.old.exe`（它继续跑），新 exe 放回原位，下次启动即生效。

```powershell
ngu.exe                                  # 窗口模式（自带 HTTP 服务 + 窗口）
ngu.exe --serve 0.0.0.0:8088             # 服务器模式（壳 + 工作进程），默认 home=%USERPROFILE%\.nguruvilu
ngu.exe --serve 127.0.0.1:8792 --home D:\ngu-home   # 换端口 / 换 home
ngu.exe --new-session -p "你好" --json   # 命令行跑一轮（事件一行一个 JSON）
ngu.exe routes --refresh                 # 看当前路由 + 拉 /models 清单
ngu.exe --script probe.lua               # 拿内核跑一个 Lua 探针（语法检查/调试）
```

### 服务器（Linux）

```bash
ngu --serve 0.0.0.0:8088                 # systemd 里就是这一条（见 packs/server-ops）
```

**硬规矩：服务器上不编译** —— 二进制只在本地 WSL 编，服务器只收二进制 / `lua/` / `ui/dist`（见下面「编译与部署」）。

## 目录结构

```
host/            Rust 宿主（34 文件）
  http.rs           HTTP 服务：入口/工作进程共用；/c/<id> 代理、/events SSE、/api/*、静态 dist
  worker.rs         起/找每个对话的工作进程（互斥单实例）、conversation-<id>.log
  registry.rs       工作进程端口登记（内存 + <home>/workers.json，自动清死项）
  forward.rs        把请求字节转发给某个会话的工作进程（只认回环）
  session_read.rs   读会话 + 截断（按体积预算，最近的尾）+ 内联图片占位 + 流式草稿合并
  lua.rs / image.rs / base64.rs / sq.rs / cancel.rs / window.rs / procs.rs / main.rs
lua/             Lua 5.5 内核（74 文件）—— 可放 exe 旁覆盖内嵌版
  cli/             入口（main.lua: serve/window/设置提交/事件循环；run.lua: 跑一轮 / .running 标记）
  agent/           loop.lua（流式、工具调用、草稿落盘）、spawn、renew、delegate 检查
  llm/             api/ 四种协议（openai-completions / openai-responses / anthropic-messages /
                   google-generative）、wire.lua、provider(s).lua、catalog.lua
  tools/           read/write/edit/bash/read_image/delegate/mcp…（builtin.lua 注册）
  session/         append.lua（append-only + arrange）、list.lua（清单/缓存/空会话规则）、new/read
  settings.lua     设置读取/写入/路由（provider/model/base_url/key 的优先级都在这里）
  message.lua      消息 & 图像规范化（url / detail / file_id / file_data）
ui/              React 界面源码 + 构建产物 dist/
  src/app/App.tsx       对话页（嵌入式 /c/<id>/ 时隐藏侧栏、左右面板收进窄屏规则）
  src/components/       Sidebar / ChatStream / Composer / Settings …
  dist/                 构建产物（**要进版本**：启动.cmd 依赖它）
packs/           包（server-ops 等），带 assembly.yaml + ngu.index.json
scripts/         server/  build-linux.sh（本地 WSL 构建）、swap-binary.sh / deploy-kernel.sh /
                          extract-ui.sh（服务器部署，带校验与防误删）
                 debug/   probe-syntax.lua（74 个 lua 全 load 的语法探针）、cdp-mobile.js / cdp-shot.js
                 fixtures/（包测试夹具）、desktop/
host/shell.html  服务器壳页（对话列表 + iframe）—— 编进二进制
install.ps1      桌面安装（不改名杀进程）
package.ps1      打可搬目录（exe + lua + ui/dist → portable/）
build.rs         编译期把 lua/ 与 ui/dist/ 打进二进制
```

## 状态文件（`<home>` 默认 `~/.nguruvilu`，Windows `%USERPROFILE%\.nguruvilu`）

```
settings.json            设置（27 个键左右，见此下）
credentials.json         按 provider 存 key：{"deepseek":"sk-...",...}（不进 settings.json）
sessions/<id>.jsonl      会话：第一行 header，之后 message / partial（append-only）
sessions/<id>.running    回合在跑：{at, session, pid}（session.start 写，session.end 删）
sessions/<id>.partial    正在流的草稿：{turn, text, thinking, at}（每 ~400 字覆盖写；没有 .running 就不认）
sessions/<id>/settings.json  可选：这个会话自己的 route/model/api/image_* 覆盖
delegate/<name>.log      子代理日志（只留最近 120 个，见 lua/tools/delegate.lua prune_logs）
workers.json             会话 → 工作进程端口（死项在查/起时清掉）
models.json              /models 缓存：{base_url: {at, api, items:[{id,name,context,endpoints}]}}
conversation-<id>.log    工作进程的 stdout/stderr（每次起进程覆盖写）
```

设置里常用的键：`model` `base_url` `api_key`（legacy 平铺）· `route = {provider, model, api}` · `providers.<id> = {base_url, api, name}` · `api`（默认协议）· `reasoning_effort` / `extra_body` · `context_window` `max_output_tokens` `compact_percent` · `stream_idle_secs` · `tool_timeout_secs` · `image_auto_compress` `image_compress_over_kb` `image_max_side` `image_jpeg_quality` · `worker_idle_secs` · `delegate_cli` · `packs`。

路由优先级（都在 `lua/settings.lua::route`）：会话覆盖 → 全局 `route` → `providers[provider]` 声明 → 内置厂商声明（`llm/providers.lua`）→ 遗留平铺键；key：`credentials[provider]` → 平铺 `api_key`（只有 legacy 才回退）→ 环境变量（`NGU_<ID>_API_KEY` / 厂牌 env）。选了一家之后平铺 `api_key` 不再顶替。

## 架构要点（踩过的坑都在源码注释里）

1. **入口 与 工作进程**：`--serve` 的那个进程是入口：服务壳页、`/api/sessions` 清单、设置、`/c/<id>` 代理；某个对话要跑回合时入口 `worker::ensure` 起一份 `ngu --serve 127.0.0.1:<port> --session <id>`（`NGU_WORKER=1`，`setsid` 脱离），端口进 `workers.json`。`ensure` 有互斥锁（同一会话只起一份）。
2. **`/c/<id>/…` 代理**：有工作进程 → 字节转发（含 `/events` SSE）；没有 → 只在 `POST …/api/prompt` 时 `ensure`，其余**摘掉 `/c/<id>` 前缀落回入口自己的路由**（页面走 `dist/index.html`、读会话读盘、`/events` 走入口 bus）。因此「打开一个对话」不再派生进程。
3. **工作进程空闲退出**：`host.idle_secs()` + `host.sse_clients()`；`main.lua::serve` 循环里（`handle_prompt` 是阻塞的，能走到那里说明没回合在跑）`idle ≥ worker_idle_secs` 且无 SSE 订阅 → `return 0`。入口不退出。测试可用 `NGU_WORKER_IDLE_SECS=10` 覆盖。
4. **事件触发（不轮询）**：`run.lua` 在 `session.start/end` 写/删 `.running` 并 `POST {入口}/api/internal/changed`；入口 HTTP 只置原子脏位 `SESSIONS_DIRTY`；内核循环看到 `host.sessions_dirty()` → `M.publish()` + `host.emit({"ev":"sessions.changed"})`；壳 `EventSource('/events')` 收到才 `fetch('/api/sessions')`。兜底只有入口内核每 ~10 秒与壳 30 秒各一次。
5. **流式草稿**：`agent/loop.lua` 每 ~400 字把 `{turn, text, thinking}` **覆盖写**入 `<id>.partial`（不是 append，避免 O(n²) 撑大 jsonl）；最终 assistant 消息带同一 `turn`；`session_read.rs` 只在 `.running` 在时把草稿合成一条 `streaming:true` 的消息（没有标记的残迹不认）。
6. **连接预算**：HTTP/1.1 每主机 6 条连接；每个 iframe 一条 SSE。壳最多留 6 个 iframe，隐藏的停 SSE（`postMessage {ngu:'hide'|'show'}`），iframe 再显示时重读盘。
7. **手机/窄屏**：壳 ≤760px 变「☰ 对话」抽屉 + 遮罩（aside 是 fixed 覆盖层，`translateX(0)` 而不是 `transform:none`——Chrome 里后者 transition 会卡住）；嵌入页 ≤900px 隐藏两块 fixed 面板（`display:none !important`，它们是 inline style）并把 `.nv-main` 的 380px 走廊清零。
8. **日志**：`conversation-<id>.log` 每次起进程覆盖写；子代理日志是子进程输出重定向，`delegate.lua` 起子代理前 `prune_logs()` 只留最近 120 个文件。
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
- 服务器根盘只有 ~2GB 余量，旧的 `ngu.prev-*` 备份 `swap-binary.sh` 自动只留最新 3 个。

## 自检 / 调试套路（都是这项目里用过、有数的）

```powershell
# 手机视口（390×844）看布局：debug Chrome + CDP（headless --screenshot 在 SSE 页面会挂）
chrome --remote-debugging-port=9333 --user-data-dir=tmp\cdp --no-first-run about:blank
node scripts\debug\cdp-mobile.js http://111.229.224.168:8088 tmp <会话id>   # Emulation.setDeviceMetricsOverride + captureScreenshot
# /api/sessions 里 running / title / 空会话标题（（新对话 · 还没发消息））；列表刷新只在收到 sessions.changed 之后
curl http://127.0.0.1:8792/api/sessions
# 会话读（截断 + 草稿合并在后端）；无 .running 时不会出现幽灵 streaming
curl http://127.0.0.1:8792/c/<id>/api/sessions/<id>
# Lua 语法：74 个文件全 load 一遍
ngu --script scripts/debug/probe-syntax.lua
```

## 文档入口

- **本 README** —— 用法、目录、架构要点、状态文件、编译部署、自检
- **`AGENTS.md`** —— 改代码时必须守的规矩（不杀进程、服务器不编译、Lua 5.5 约束、不要做的事）
- **源码注释** —— 每个"为什么"都在注释里（尤其 `host/*.rs`、`lua/cli/*.lua`、`ui/src/app/App.tsx`），改之前先读

开发过程留下的任务提示词（`task-*.md`）、子代理交付记录（`done-*.md`）与内部任务书**不在仓库里**
（那是过程产物，曾混在 `docs/` 里；现在归档在仓库外，见下）。

