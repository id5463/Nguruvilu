# 任务：卸载

## 边界

**只写 `I:
guruvilu-v2\lua/pack/uninstall.lua`。** 别的文件一个都不许碰。

## 代码上限

**120 行代码**（不含注释、空行）。

## 注释

只在"为什么"不显然时写一句。

## 要实现

```lua
pack.uninstall(name)  -- -> true | nil, err
```

打 `.ngu-disabled` 标记而不是删文件（用户可能还想留着）。

## 约定

- Lua：不写全局变量；不 `require` 兄弟模块
- `require "pack.uninstall"`
- `host.*` 已可用：`fs` `proc` `net` `sq` `log` `now` `uuid` `json_encode` `json_decode`

## 交付

`docs/done-pack-uninstall.md` 三行：行数 / 验证 / 没做。

40 步。
