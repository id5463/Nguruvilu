# 任务：安装账本

## 边界

**只写 `I:
guruvilu-v2\lua/pack/ledger.lua`。** 别的文件一个都不许碰。

## 代码上限

**150 行代码**（不含注释、空行）。

## 注释

只在"为什么"不显然时写一句。

## 要实现

```lua
ledger.record { name, version, files }  -- 每个文件的哈希
ledger.verify(name)                     -- -> {ok, changed = {path...}}
ledger.list()
```

账本在 `<home>/installed.json`。哈希用 `host.fs.hash`。

## 约定

- Lua：不写全局变量；不 `require` 兄弟模块
- `require "pack.ledger"`
- `host.*` 已可用：`fs` `proc` `net` `sq` `log` `now` `uuid` `json_encode` `json_decode`

## 交付

`docs/done-pack-ledger.md` 三行：行数 / 验证 / 没做。

40 步。
