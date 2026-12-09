# 任务：回合续跑

## 边界

**只写 `I:
guruvilu-v2\lua/agent/renew.lua`。** 别的文件一个都不许碰。

## 代码上限

**100 行代码**（不含注释、空行）。

## 注释要求

只在"为什么"不显然时写一句。不写散文，不解释"做了什么"。

## 要实现

```lua
agent.renew { reason }  -- -> {renewed=true, reason}
```

当前回合正常收尾（消息全部落盘），返回标记，调用方看到就立刻在同一会话上起下一回合。
**不新起进程。** 用途：装完包后本回合要用新工具表。

## 约定

- Lua：不写全局变量；不 `require` 兄弟模块（需要的东西用参数传）
- 文件是 `lua/agent/renew.lua`，`require "agent.renew"`
- `host.fs` / `host.proc` / `host.net` / `host.sq` 已经能用，直接调

## 交付

`docs/done-agent-renew.md` 三行：

```
行数: 代码 X / 注释 Y
验证: 跑了什么、看到什么（没法跑写"未运行"）
没做: 哪些没做
```

40 步。
