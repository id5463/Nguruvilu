# 任务：一轮对话的循环

## 边界

**只写 `I:
guruvilu-v2\lua/agent/loop.lua`。** 别的文件一个都不许碰。

## 代码上限

**200 行代码**（不含注释、空行）。

## 注释要求

只在"为什么"不显然时写一句。不写散文，不解释"做了什么"。

## 要实现

```lua
agent.run { session, prompt, settings }  -- -> {text, steps, tool_calls, usage, new_messages}
```

循环：发请求 → 收事件 → 有工具就并行跑 → 再发请求 → 直到模型不再要工具。
**没有 max_steps。** 预算属于包。停止只有两个来源：`cancel` 信号、mission 挂起。

## 约定

- Lua：不写全局变量；不 `require` 兄弟模块（需要的东西用参数传）
- 文件是 `lua/agent/loop.lua`，`require "agent.loop"`
- `host.fs` / `host.proc` / `host.net` / `host.sq` 已经能用，直接调

## 交付

`docs/done-agent-loop.md` 三行：

```
行数: 代码 X / 注释 Y
验证: 跑了什么、看到什么（没法跑写"未运行"）
没做: 哪些没做
```

40 步。
