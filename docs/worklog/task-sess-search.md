# 任务：跨会话检索

## 边界

**只写 `I:
guruvilu-v2\lua/session/search.lua`。** 别的文件一个都不许碰。

## 代码上限

**150 行代码**（不含注释、空行）。超了就是没切好，回去砍。

## 注释要求

**只在"为什么"不显然的地方写一句。** 不要写散文，不要解释"做了什么"（代码自己说）。

## 要实现

```lua
session.search(query, {limit, scope})  -- -> { {session, idx, role, snippet} }
```

`snippet` 最多 200 字符。**返回位置不返回全文**。

SQLite 索引在 `<home>/index.sqlite`，表 `messages(session, idx, role, text)`。连索引用 `host.sq`。索引不存在就扫 JSONL 建一遍。

## 语言约定

- Rust 文件：`use anyhow::{Result, Context};`，错误用 `anyhow`
- Lua 文件：不写全局变量（Lua 5.5 会报错）；不 `require` 兄弟模块
- 文件名 `lua/session/search.lua`，Lua 里用 `require "session.search"`

## 交付

写完在 `docs/done-sess-search.md` 里写三行：

```
行数: 代码 X / 注释 Y
验证: 跑了什么命令、看到什么（没法跑就写"未运行"）
没做: 哪些没做
```

## 步数

40 步。跑完 `cargo build` 通过（或者说明需要主代理加什么依赖）。
