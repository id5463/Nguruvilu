# 任务：清单读取

## 边界

**只写 `I:
guruvilu-v2\lua/pack/manifest.lua`。** 别的文件一个都不许碰。

## 代码上限

**150 行代码**（不含注释、空行）。

## 注释

只在"为什么"不显然时写一句。

## 要实现

```lua
pack.manifest(dir)  -- -> {format_version, name, version, license, kernel_version, skills, plugins, components, soul, models, ...}
```

读 `ngu.index.json`。缺字段给默认值，不报错（旧包可能没有新字段）。

## 约定

- Lua：不写全局变量；不 `require` 兄弟模块
- `require "pack.manifest"`
- `host.*` 已可用：`fs` `proc` `net` `sq` `log` `now` `uuid` `json_encode` `json_decode`

## 交付

`docs/done-pack-manifest.md` 三行：行数 / 验证 / 没做。

40 步。
