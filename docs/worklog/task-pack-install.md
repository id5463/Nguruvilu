# 任务：安装

## 边界

**只写 `I:
guruvilu-v2\lua/pack/install.lua`。** 别的文件一个都不许碰。

## 代码上限

**180 行代码**（不含注释、空行）。

## 注释

只在"为什么"不显然时写一句。

## 要实现

```lua
pack.install { dir, as }  -- -> {name, version, files}
```

复制到 `<home>/packs/<name>-<version>/`。装完写账本。

## 约定

- Lua：不写全局变量；不 `require` 兄弟模块
- `require "pack.install"`
- `host.*` 已可用：`fs` `proc` `net` `sq` `log` `now` `uuid` `json_encode` `json_decode`

## 交付

`docs/done-pack-install.md` 三行：行数 / 验证 / 没做。

40 步。
