# 交付：`lua/session.lua`

## 行数

| | 行 |
|---|---:|
| 代码 | 215 |
| 注释 | 55 |
| 空行 | 27 |
| 合计 | 297 |

代码 215 ≤ 350 预算。

## 导出

`require "session"` 得到一张表，六个函数，与契约 5.3 逐字一致：

| 签名 | 实现位置 |
|---|---|
| `session.new { model, cwd }` | 转 `session.new` |
| `session.append(s, messages)` | 转 `session.append` |
| `session.load(id)` | **本文件实现** |
| `session.list()` | 转 `session.list` |
| `session.read(id, {from,count,around,grep,radius})` | 转 `session.read`，**坐标在此统一** |
| `session.search(query, {limit,scope})` | 转 `session.search` |

无全局变量，无 `session.handlers` 之类的内部表外泄。

## 这一层做了什么

派任务时仓库里只有 `lua/session.lua` 一个文件；实际开工时仓库已经拆成
`lua/session/{new,append,read,list,search}.lua` 五个（别的子代理并行交付），
`init.lua` 的 `ORDER` 也改成了这五个名字。所以我写的是**装配层**，只有两件事是新的：

1. **`session.load`——没有别的地方实现它。** 契约 5.3 有，五个子模块里没有。
   它把整个 JSONL 还原成一段完整历史：header 归 header，消息归 `messages`，
   `injection`/`stats`/`compaction`/`packs` 这些证据行跳过（重放它们会让模型
   重新看见早已过期的注入文本），坏行丢进 `dropped` 而不是让整段对话读不出来。

2. **`read` 的坐标统一。** `session/read.lua` 的 `idx` 是"文件行号减 header"，
   `session/search.lua` 的 `idx` 是消息序号。中间夹着 injection/stats 行，两者会
   越差越远——实测真实会话 `20261109-184157-8ba825` 的第 9000 条消息差了 **4427** 位。
   契约说"search 返回位置、模型拿位置去读"，这条链路原本是断的。
   现在 `read` 对外统一用**消息序号**，与 `list` 报的条数、`search` 报的 `idx` 同一套坐标。

## 验证

真 Lua 5.5（`./target/debug/ngu.exe`，`ngu 0.1.0 / Lua 5.5 / windows-x86_64`），
真 `host.fs`、真 `host.sq`、真 SQLite 文件。被测文件是仓库里那一份原件，一行没拷没改。
唯一的替身是 `host.json_encode`/`host.json_decode`——宿主至今没装（`host/lua.rs` 只
install 了 `fs`/`proc`/`net`/`sq`），测试脚本在临时目录里补了个纯 Lua 编解码器。

脚本都在仓外 `C:\Users\a\AppData\Local\Temp\ngu-session-test\`，不碰内核。

| 脚本 | 结果 | 覆盖 |
|---|---|---|
| `init.lua` | **57 passed, 0 failed** | 导出面、new/append/load 往返、**tool 结果插回原位**、末尾半行丢弃、injection/stats 不入历史、坏行进 `dropped`、read 三种模式、search 位置与片段、list 的 running/title/updated_at、`_G` 零泄漏 |
| `edge.lua` | **36 passed, 0 failed** | 空会话、`count=0` 读到尾、`from` 越界、`radius=0`/超大 radius 自动裁、grep 的 `from=0` 与逐条 `idx`、11 种参数校验抛错；**6 个真实会话上 `list.messages == read.total == #load.messages`** |
| `align.lua` | **8 passed, 0 failed** | 真实会话上 **search 的每个 `idx` 都能被 `read` 精确打开**、`from={1,181,182,500,4627,9000}` 与 `load` 逐条一致（181/182 是注入行打断处）、`around=<message id>` 回到同一序号 |
| `real.lua` | **14 passed, 1 failed** | 最大真实会话 9,254 条 / 13823 行：load 8.5s、read 5 条 0.21s。**唯一 FAIL 是旧文件自己的伤**，见下 |

### 那个 FAIL 是什么

真实会话里有 8 处 `tool_calls` 后面没有紧跟它的结果——用 Python 独立逐行核验，
是文件里本来就这样（正是任务书说的旧版 400 bug 留下的历史），不是我读漏了：
4203 次 tool_calls 里 4195 次完好，8 处断裂。`load` 忠实地还原了它；`append`
遇到这种历史会拒绝写入而不是照着写错（`session/append.lua` 的行为）。

## 没做

1. **`session.branch` 没做。** 任务书第 3 条明确说先不做。
   此外它不在契约 5.3 的导出里，而 `init.lua` 的 `ORDER` 目前也只装配五个子模块。
2. **压缩、分支不在本文件。** 契约 5.8 把 `compact` 列成独立模块；`load` 只把
   `compaction` 行当证据跳过，不做重放折叠。旧版 `session.rs` 里 500 行的
   `replay_compactions` + 指纹/锚点防错位机制没搬——那是 `compact` 的地盘。
3. **`read` 走两遍文件。** 先 `line_map` 数一遍消息行（不解码，只匹配 `"type"`），
   再交给 `session/read.lua` 切片。大文件上是 2×IO。要一遍过需要改 `read.lua`，
   那是别人的文件。8,200 行的会话实测 0.21s，可接受。
4. **`load` 不做增量。** 每次都整文件读。7,299 条的会话约 8s，因为每行都要
   `host.json_decode`。要快得靠 `host.sq` 索引或缓存，属于 `search`/上层的事。
5. **`running` 只判 `<id>.lock` 存在，不判陈旧。** 进程崩掉留下的 lock 会让会话
   永远显示 running。判陈旧需要 pid + `host.proc.alive`，而 lock 文件的格式还没人定。
   这一点与 `session/list.lua` 保持一致。
6. **`host.json_encode`/`host.json_decode` 宿主未实现**（契约 3.5 有，`host/` 里没有）。
   本文件按契约签名调用，宿主挂上后不用改。在那之前整个模块跑不起来。
7. **没跑 `cargo build` 的完整通过验证**——与本文件无关，但如实报告：`host/net/`
   那批还在改（`reqwest` 依赖）。纯 Lua 文件本来也不进编译。
8. **没提交 git**，也没删临时目录（方便复核）。
