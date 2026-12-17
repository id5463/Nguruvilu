# 任务：注入引擎

## 边界

**只写 `I:
guruvilu-v2\lua/context/build.lua`。** 别的文件一个都不许碰。

## 代码上限

**200 行代码**（不含注释、空行）。

## 注释要求

只在"为什么"不显然时写一句。不写散文，不解释"做了什么"。

## 要实现

```lua
context.build { settings, prompt, step }  -- -> {prefix={}, tail={}, activated={}, budget_used=n}
```

注入来源：人格、任务条、技能目录、注入规则文件。
每条注入带一个名字（`activated` 里返回），好让事件流显示注入了什么。

## 约定

- Lua：不写全局变量；不 `require` 兄弟模块（需要的东西用参数传）
- 文件是 `lua/context/build.lua`，`require "context.build"`
- `host.fs` / `host.proc` / `host.net` / `host.sq` 已经能用，直接调

## 交付

`docs/done-context-build.md` 三行：

```
行数: 代码 X / 注释 Y
验证: 跑了什么、看到什么（没法跑写"未运行"）
没做: 哪些没做
```

40 步。
