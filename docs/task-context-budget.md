# 任务：注入预算

## 边界

**只写 `I:
guruvilu-v2\lua/context/budget.lua`。** 别的文件一个都不许碰。

## 代码上限

**120 行代码**（不含注释、空行）。

## 注释要求

只在"为什么"不显然时写一句。不写散文，不解释"做了什么"。

## 要实现

```lua
context.budget.allocate(entries, max_tokens)  -- -> {{entry, granted}}
```

按优先级分配 token。超了就给优先的，后面的全给 0 并说明"预算用完"。

## 约定

- Lua：不写全局变量；不 `require` 兄弟模块（需要的东西用参数传）
- 文件是 `lua/context/budget.lua`，`require "context.budget"`
- `host.fs` / `host.proc` / `host.net` / `host.sq` 已经能用，直接调

## 交付

`docs/done-context-budget.md` 三行：

```
行数: 代码 X / 注释 Y
验证: 跑了什么、看到什么（没法跑写"未运行"）
没做: 哪些没做
```

40 步。
