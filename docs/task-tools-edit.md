# 任务：edit 工具

## 边界

**只写 `I:
guruvilu-v2\lua/tools/edit.lua`。** 别的文件一个都不许碰。

## 代码上限

**150 行代码**（不含注释、空行）。

## 注释要求

只在"为什么"不显然时写一句。不写散文，不解释"做了什么"。

## 要实现

```lua
tools.edit({path, old, new})  -- -> {text, ok}
```

替换第一处匹配。`old` 必须**唯一出现**，否则报"出现 N 次，不唯一，请给更多上下文"。

## 约定

- Lua：不写全局变量；不 `require` 兄弟模块（需要的东西用参数传）
- 文件是 `lua/tools/edit.lua`，`require "tools.edit"`
- `host.fs` / `host.proc` / `host.net` / `host.sq` 已经能用，直接调

## 交付

`docs/done-tools-edit.md` 三行：

```
行数: 代码 X / 注释 Y
验证: 跑了什么、看到什么（没法跑写"未运行"）
没做: 哪些没做
```

40 步。
