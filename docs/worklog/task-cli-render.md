# 任务：事件 → 终端输出

## 边界

**只写 `I:
guruvilu-v2\lua/cli/render.lua`。** 别的文件一个都不许碰。

## 代码上限

**180 行代码**（不含注释、空行）。

## 注释

只在"为什么"不显然时写一句。

## 要实现

```lua
render.event(ev)  -- 把一个事件写到 stdout 或 stderr
```

`text` 事件 → stdout（不加换行，流式拼接）。
`tool.start` / `tool.end` → stderr 一行摘要。
`usage` / `turn.end` → stderr 一行。
**stdout 只有对话内容**，其余全走 stderr。

## 约定

- Lua：不写全局变量；不 `require` 兄弟模块
- `require "cli.render"`
- `host.*` 已可用：`fs` `proc` `net` `sq` `log` `now` `uuid` `json_encode` `json_decode`

## 交付

`docs/done-cli-render.md` 三行：行数 / 验证 / 没做。

40 步。
