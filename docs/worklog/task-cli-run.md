# 任务：跑一轮

## 边界

**只写 `I:
guruvilu-v2\lua/cli/run.lua`。** 别的文件一个都不许碰。

## 代码上限

**180 行代码**（不含注释、空行）。

## 注释

只在"为什么"不显然时写一句。

## 要实现

```lua
cli.run { prompt, session, settings }  -- -> exit code
```

装配 agent → 跑 → 订阅事件交给 `cli.render` → 看到 `renewed` 就立刻再跑一轮。
`-p` 给一次性问答，stdin 非终端时读 stdin。

## 约定

- Lua：不写全局变量；不 `require` 兄弟模块
- `require "cli.run"`
- `host.*` 已可用：`fs` `proc` `net` `sq` `log` `now` `uuid` `json_encode` `json_decode`

## 交付

`docs/done-cli-run.md` 三行：行数 / 验证 / 没做。

40 步。
