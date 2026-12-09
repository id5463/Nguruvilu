# 怎么在这个仓库里干活

> 这份文件写给每一个接手这个仓库的 agent（包括我自己，下一轮）。
> 读完 `docs/契约.md` 再读这份。

---

## 一、这是什么

`nguruvilu` 的重写。旧版在 `I:\nguruvilu`（Rust，49 文件 55,030 行 + desktop 11,114 行），
新版在这里：**Rust 宿主约 2,000 行 + Lua 内核约 8,800 行**。

**旧版绝对不动。** 它还在跑（`C:\Users\a\Desktop\ngu-desktop.exe`）。

## 二、为什么重写

旧版的核心问题是：**包想换内核的任何东西，都必须改内核源码重新编译。**

实测的证据：

| 包 | 它被迫怎么绕 |
|---|---|
| `mcp-proxy` | 252 行改别人的 `assembly.yaml`，自己实现备份/还原/幂等 |
| `delegate` | 20 行猜 `ngu` 二进制在哪，猜错就启动 GUI 把父会话写脏 |
| `ticket` | 3 处 `args.exe \|\| NGU_EXE \|\| 'ngu'` |

根因：Lua 的模块就是一张表，`pack.install = my_install` 一行就替换。Rust 做不到——
`crate::pack::install()` 是编译期地址。

## 三、目录

```
host/          Rust 宿主（5 文件，约 2,000 行）
lua/           Lua 内核（18 模块，约 8,800 行）
ui/            前端（还没开始）
docs/          契约、任务书、交付报告
```

## 四、硬规矩

1. **`func` 只读 `docs/契约.md`**。接口不在契约里的，先问主代理，别自己发明。
2. **一个子代理只写一个文件**。入口 `lua/init.lua` 只有主代理能改。
3. **不写全局变量**。Lua 5.5 对未声明全局报错，这是故意的。
4. **不 `require` 兄弟模块**。需要的从参数拿，或从 `state` 取。
5. **每个函数上面写为什么**，不是写做什么。
6. **不留 TODO**。做不完就在交付报告里说清哪里没做。
7. **不跑 `git commit`**。主代理统一提交。

## 五、工具链

```sh
# 编译（第一次要编 Lua 源码，约 45 秒）
cd /i/nguruvilu-v2
/i/cargo/bin/cargo.exe build

# 验证 Lua 活着
./target/debug/ngu.exe --version
# -> ngu 0.1.0 / Lua 5.5 / windows-x86_64
```

**Lua 5.5 已正式发布**（`lua.org` 上是 `lua-5.5.1.tar.gz`），`mlua 0.12.3` 支持 `lua55` 特性。
用 `vendored` 特性把 Lua 源码编进二进制，所以不需要系统装 Lua。

## 六、怎么派子代理

```sh
cat docs/task-<模块>.md | /i/nguruvilu/target/release/ngu.exe --json --new-session --bare --packs none
```

**必须用 `/i/nguruvilu/target/release/ngu.exe`，不是 `ngu-desktop.exe`。**
桌面版不认 `--json`，会启动 GUI、接着父会话跑，把父对话写脏。这个坑已经踩过一次。

`--bare --packs none` 让它不加载人格、注入、技能、84 个 MCP 工具。

## 七、按什么顺序做

见 `docs/契约.md` 第五节和 `重写开发文档.md` 的迁移顺序。简版：

```
第 0 层（主代理）：骨架 + 契约                 ✅ 已完成
第 1 层（5 并行）：fs / proc / net / dispatch / message
第 2 层（5 并行）：llm 的两种 api / session / settings / window
第 3 层（5 并行）：tools / agent / compact / context / state
第 4 层（5 并行）：mcp / plugin / assembly / loader / pack
第 5 层：skills / cli / 兼容层
第 6 层：前端
```

**每层做完必须 `cargo build` 通过 + `ngu --version` 能跑，才能进下一层。**

## 八、已知的关键事实（重查很贵）

| 事实 | 值 |
|---|---|
| Lua 最新 | 5.5.1，`mlua 0.12.3` 支持（`features = ["lua55"]`） |
| 5.5 的好处 | 全局变量声明、for 变量只读、大数组省 60% 内存、增量 GC、外部字符串 |
| 旧版跨模块函数调用 | 77 处 / 43 个唯一函数 |
| 旧版死代码 | `AgentLoop` 130 行、`as_subtask` 80 行、`module_routes` 523 行、`dylib` 1,126 行 |
| 旧版错位策略 | `max_steps` + `CONTINUATION_BATCHES`，实测上限 50×3=150 次请求 |
| pi 的 provider | 50+ 家共 2,411 行，14 个 api 实现 11,843 行，一家新厂商约 20 行 |
| pi 的循环 | `agent-loop.ts` 857 行 |
| chat-demo 前端 | 14,977 行，`branches.ts` 117 行实现消息分支 |
| dsh 前端 | 79 个 `ui-*` 包，`script-realm-iframe` 做面板隔离 |

## 九、不许做的事

| 不做 | 理由 |
|---|---|
| 改 `I:\nguruvilu` | 那是生产版 |
| 用 `ngu-desktop.exe` 派子代理 | 会启动 GUI 写脏父会话 |
| 引入 CBOR | JSON 行是跨语言优势的根本 |
| 把会话搬进 SQLite | 真相永远是 JSONL，SQLite 只做索引 |
| 在内核里放 `max_steps` | 预算属于包 |
| 引第三方 Lua 库 | 内核只依赖 `host.*` |
