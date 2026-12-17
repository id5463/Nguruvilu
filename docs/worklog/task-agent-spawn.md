# 任务：怎么起一个干净的一次性 agent

## 边界

**只写 `I:
guruvilu-v2\lua/agent/spawn.lua`。** 别的文件一个都不许碰。

## 代码上限

**120 行代码**（不含注释、空行）。

## 注释要求

只在"为什么"不显然时写一句。不写散文，不解释"做了什么"。

## 要实现

```lua
agent.spawn { prompt, cwd, packs, bare }  -- -> {exe, args, env}
```

只回答"用什么命令能跑一个干净的一次性 agent"，**不启动**（怎么起由调用方决定）。
`exe` 用 `host.proc.pid()` 反查自己的路径，同目录找 `ngu.exe`。
`args` 至少含 `--json --new-session --bare --packs none`。

## 约定

- Lua：不写全局变量；不 `require` 兄弟模块（需要的东西用参数传）
- 文件是 `lua/agent/spawn.lua`，`require "agent.spawn"`
- `host.fs` / `host.proc` / `host.net` / `host.sq` 已经能用，直接调

## 交付

`docs/done-agent-spawn.md` 三行：

```
行数: 代码 X / 注释 Y
验证: 跑了什么、看到什么（没法跑写"未运行"）
没做: 哪些没做
```

40 步。
