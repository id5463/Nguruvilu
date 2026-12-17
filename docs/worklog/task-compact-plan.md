# 任务：压多少留多少

## 边界

**只写 `I:
guruvilu-v2\lua/compact/plan.lua`。** 别的文件一个都不许碰。

## 代码上限

**120 行代码**（不含注释、空行）。

## 注释要求

只在"为什么"不显然时写一句。不写散文，不解释"做了什么"。

## 要实现

```lua
compact.should(tokens, window)     -- -> boolean
compact.plan(messages, keep)       -- -> {summarize, keep} | nil
```

`keep` 是保留条数。切分点不许落在 `role="tool"` 上（那会切断 tool_calls 和它的结果）。

## 约定

- Lua：不写全局变量；不 `require` 兄弟模块（需要的东西用参数传）
- 文件是 `lua/compact/plan.lua`，`require "compact.plan"`
- `host.fs` / `host.proc` / `host.net` / `host.sq` 已经能用，直接调

## 交付

`docs/done-compact-plan.md` 三行：

```
行数: 代码 X / 注释 Y
验证: 跑了什么、看到什么（没法跑写"未运行"）
没做: 哪些没做
```

40 步。
