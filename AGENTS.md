# 开发约定

给接手这个仓库的人 / agent。**用户文档在 [README.md](README.md)**；这份只写改代码时必须守的规矩，
以及那些重查很贵的坑（它们也写在相应源码的注释里，改之前先读）。

## 结构（当前）

```
host/            Rust 宿主（34 个 .rs，加 shell.html / console.html 共 36 个文件）：http / worker / registry / forward /
                 session_read / session_fork / agents / image / lua / sq / …；三个子目录 fs/(6) proc/(5) net/(6)
lua/             Lua 5.5 内核（81 个 .lua；`find lua -name '*.lua' | wc -l`）：cli / agent / llm（四种协议）/ tools / session / settings /
                 mcp / pack / compact / skills / assembly / loader / plugin / compat / serve …
ui/              React 界面（ui/src 27 个文件；ui/dist 66 个文件，是构建产物，要进版本）
packs/           包（server-ops 等）
scripts/         audit.ps1（只读审查）· certify.ps1（分节认证）· server/（构建与部署脚本）·
                 debug/（探针：probe-syntax.lua、pack-load-probe.lua、cdp-*.js）·
                 fixtures/（测试夹具）· desktop/
install.ps1      桌面安装（不杀正在跑的进程）     package.ps1  打可搬目录（只放 ngu.exe + 启动.cmd + VERSION.txt）
build.rs         编译期把 lua/ 与 ui/dist/ 打进二进制
```

## 硬规矩

1. **服务器上不编译。** Linux 二进制只在本地 WSL 里编（`scripts/server/build-linux.sh`，离线、产物落 `tmp/ngu-linux`）；
   服务器只收二进制 / `lua/` / `ui/dist`（上传后在 `/home/ubuntu/guruvilu2` 跑 `swap-binary.sh` / `deploy-kernel.sh` / `extract-ui.sh`）。
2. **编译/部署不杀正在跑的进程。** 桌面安装用 `install.ps1` 的改名替换（正在跑的 exe 被挪成
   `ngu.old-<yyyyMMdd-HHmmss>.exe`，它继续跑；写死的 `ngu.old.exe` 可能正被上一轮的进程占着，挪不进去）；
   服务器 `swap-binary.sh` 只 `systemctl restart` 入口（工作进程是 setsid 起的），不要去 `pgrep kill` 它们。
3. **部署脚本先解到临时目录、校验，再换真实目录。** 不能在"包缺失/损坏"时 `rm -rf` 掉 `lua/` 或 `ui/`（踩过：第二遍空跑把服务器内核清空过几分钟）。
4. **target 放 SSD。** `CARGO_TARGET_DIR=C:\ngu-target`（用户环境变量已设）；别往 `I:`（那块是 HDD）写。
5. **cargo build 用后台任务**（或给宽裕超时）。之前 600 秒超时把 cargo 杀了、孤儿子进程还在编，锁住 target 5 小时。
6. **Lua 5.5**：全局变量必须显式 `local`（内核故意让你报错）；模块之间不许 `require` 兄弟模块（要的东西从参数 / state 拿）；
   不引第三方 Lua 库——内核只依赖 `host.*`。
7. **注释写"为什么"**，不写"做什么"。很多约束（事件驱动、连接预算、内嵌 vs 磁盘内核、`!important`、`translateX(0)` 之类）只在注释里，改之前先读。
8. **会话真相永远是 `sessions/<id>.jsonl`（append-only）**；读的时候按体积取尾、合并正在流的草稿；SQLite 只做索引，不做真相
   （`session/search.lua` 建 `<home>/index.sqlite`：`content` + `tool_calls` + **`reasoning`** 都进索引，
   `.partial` 草稿不进 —— 它还不是历史；索引删掉重扫一遍就补回来）。
9. **模型名、协议不写死**：走 `settings.route` + `llm/providers.lua` + `llm/catalog.lua`（`/models` 清单按 base_url 缓存）。
10. **key 只进 `credentials.json`**；界面/清单只回 `has_key`，永远不回真值；不要把 key 写进 settings.json 或日志。
    「有没有 key」的判据要认**两条路**（`cli/main.lua::publish_settings`）：settings.json 那一层的
    `api_key` **以及 `credentials.json`** —— 界面「存 key」写的是后者，只扫 settings.json 会让按本规矩存完
    key 的设置页永远显示"还没设置"（凭据那份只报 `api_key_hint="已配置"`，不传值）。
11. **改完要真跑一遍**（curl / 浏览器 / 脚本 / 后台任务出数），把数字贴出来；"应该好了"不算。
    Lua 改动的第一关是 `ngu --script scripts/debug/probe-syntax.lua`（输出 `kernel: <目录>` + `checked N files, 0 bad`；
    根目录跟着 `NGU_LUA` → `package.path` 第一段 → `./lua` 走，找不到内核就报候选并退出 1 —— 别看漏那行 `kernel:`）。
12. **推送两个远端**：`origin`（nguruvilu-v2）和 `source`（Nguruvilu），main 一条线；直连被重置时走系统代理
    `git -c http.proxy=http://127.0.0.1:7897 push origin HEAD:main`。
13. **过程产物不进仓库**：给编码 agent 的任务提示词（task-*.md）、子代理交付记录（done-*.md）、内部任务书不进可见内容；
    要留就留在仓库外的归档目录（本机 `I:\guruvilu-archive-*/`）。
14. **包 = 本机可执行代码，界面那一半和 app 同源。** `ngu pack install` 装进去的东西不是配置数据：
    它的 `ui/slot.js`（插槽脚本）、`ui/panel.html`（右栏 iframe，被"同源"送出）、`theme.css`，以及它的
    插件 / MCP 服务器 / 技能都在和这个 app 一样的权限下跑（能读界面上的会话、能调 `bash`）。这是**有意为之**：
    同源才让它能换配色、往消息旁挂东西、加自己的工具，不受框架限制（`ui/src/services/slots.ts` 开头
    那两段注释写的就是这件事）。所以别再往"给插槽加个安全沙箱"的方向做 —— 同源之下没有那条边界可收；也别在文档里
    把它说得像"只能放纯数据的配置"。真正的边界在**装之前**：`README.md` 里那段「装包之前先看一眼」是给用户
    的同一句话。远程安装不校验摘要，但会打印这次下载的 `sha256`（留痕，不是保证；见 `lua/pack/install.lua`
    的 `fetch_remote` 注释）。

## 构建 / 部署速查

```powershell
# Windows（SSD）
$env:CARGO_TARGET_DIR = 'C:\ngu-target'; cargo build --release --offline
Copy-Item 'C:\ngu-target\release\ngu.exe' ngu.exe -Force; .\install.ps1

# Linux（WSL）
wsl -d Ubuntu -- bash -lc "bash /mnt/i/guruvilu-v2/scripts/server/build-linux.sh"

# 前端
cd ui; npm run build      # = tsc --noEmit && vite build → ui/dist（进版本；内嵌进二进制靠 build.rs）

# 服务器（先上传三个包，再在 /home/ubuntu/guruvilu2 里跑）
bash swap-binary.sh b2-bin-NN
bash deploy-kernel.sh b2-lua-NN.tgz     # 解出 ≥50 个 lua 才动手（README 里现在有 81 个）
bash extract-ui.sh b2-ui-NN.tgz
```

## 不要做

| 不做 | 理由 |
|---|---|
| 改 `I:\nguruvilu`（旧的生产版） | 那是 v1，还在跑 |
| 用桌面版 exe 派子代理 | 不认 `--json`，会开窗口写脏父会话；用 `ngu.exe --json --new-session -p -` |
| 把界面/内核的请求改成"定时轮询" | 清单、running、流式都是事件触发；只有小兜底定时器 |
| 打开对话页就起工作进程 | 只有发消息（`POST …/api/prompt`）才 `worker::ensure`（`host/http.rs:423`、`:478`）；另外壳的「新建对话」`POST /api/shell/new`（`:925`，入口与桌面窗口能建、worker 不许）与管理端 `POST /api/procs/start`（`host/procs.rs:206`::start）也会 ensure —— 打开页面 / 读会话 / 连 `/events` 的 GET 不会 |
| 在内核里放 `max_steps` 之类策略 | 预算属于包/设置 |
| 把会话搬进 SQLite | JSONL 是真相，索引可以重建 |
