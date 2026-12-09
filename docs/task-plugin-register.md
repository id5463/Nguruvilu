# 任务：让插件 register 真的生效

## 边界

**只写 `I:
guruvilu-v2\lua/plugin/register.lua`。** 别的文件一个都不许碰。

## 代码上限

**150 行代码**（不含注释、空行）。

## 注释

只在"为什么"不显然时写一句。

## 要实现

```lua
plugin.register { plugin_id, name }  -- -> true | false
plugin.next { plugin_id, name, layer, args }  -- -> result
```

接到 `dispatch.register` 上。**旧内核的 RouteHost 全仓 0 实现，插件发 register 只收到 `no route host installed`，这个洞必须堵上。**

## 约定

- Lua：不写全局变量；不 `require` 兄弟模块
- `require "plugin.register"`
- `host.*` 已可用：`fs` `proc` `net` `sq` `log` `now` `uuid` `json_encode` `json_decode`

## 交付

`docs/done-plugin-register.md` 三行：行数 / 验证 / 没做。

40 步。
