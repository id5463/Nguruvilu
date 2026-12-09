# 任务：参数解析

## 边界

**只写 `I:
guruvilu-v2\lua/cli/args.lua`。** 别的文件一个都不许碰。

## 代码上限

**150 行代码**（不含注释、空行）。

## 注释

只在"为什么"不显然时写一句。

## 要实现

```lua
cli.args(argv)  -- -> {command, flags, positionals}
```

支持 `--key value`、`--key=value`、`-p value`、`--flag`（布尔）。
子命令：`run` `sessions` `stats` `config` `pack` `routes` `doctor` `--version`。

## 约定

- Lua：不写全局变量；不 `require` 兄弟模块
- `require "cli.args"`
- `host.*` 已可用：`fs` `proc` `net` `sq` `log` `now` `uuid` `json_encode` `json_decode`

## 交付

`docs/done-cli-args.md` 三行：行数 / 验证 / 没做。

40 步。
