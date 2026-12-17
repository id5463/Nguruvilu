# 任务：摘要生成

## 边界

**只写 `I:
guruvilu-v2\lua/compact/summary.lua`。** 别的文件一个都不许碰。

## 代码上限

**150 行代码**（不含注释、空行）。

## 注释要求

只在"为什么"不显然时写一句。不写散文，不解释"做了什么"。

## 要实现

```lua
compact.summary { messages, model, client }  -- -> text
```

摘要是给另一个 LLM 看的交接：当前进展、约束、剩下什么、关键数据。
**不许把历史当作对话回放**——那是新的一次单用途提问。

## 约定

- Lua：不写全局变量；不 `require` 兄弟模块（需要的东西用参数传）
- 文件是 `lua/compact/summary.lua`，`require "compact.summary"`
- `host.fs` / `host.proc` / `host.net` / `host.sq` 已经能用，直接调

## 交付

`docs/done-compact-summary.md` 三行：

```
行数: 代码 X / 注释 Y
验证: 跑了什么、看到什么（没法跑写"未运行"）
没做: 哪些没做
```

40 步。
