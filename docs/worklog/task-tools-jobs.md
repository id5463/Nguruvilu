# 任务：后台作业

## 边界

**只写 `I:
guruvilu-v2\lua/tools/jobs.lua`。** 别的文件一个都不许碰。

## 代码上限

**150 行代码**（不含注释、空行）。

## 注释要求

只在"为什么"不显然时写一句。不写散文，不解释"做了什么"。

## 要实现

```lua
jobs.start {command, cwd}   -- -> {id}
jobs.list()                 -- -> {{id, command, running, exit}}
jobs.output(id, tail)       -- -> {text}
jobs.kill(id)               -- -> true
```

作业就是 `host.proc.spawn` 起的进程 + 一个日志文件在 `<home>/jobs/<id>.log`。

## 约定

- Lua：不写全局变量；不 `require` 兄弟模块（需要的东西用参数传）
- 文件是 `lua/tools/jobs.lua`，`require "tools.jobs"`
- `host.fs` / `host.proc` / `host.net` / `host.sq` 已经能用，直接调

## 交付

`docs/done-tools-jobs.md` 三行：

```
行数: 代码 X / 注释 Y
验证: 跑了什么、看到什么（没法跑写"未运行"）
没做: 哪些没做
```

40 步。
