# 任务：进程插件 JSON 行协议

## 边界

**只写 `I:
guruvilu-v2\lua/plugin/protocol.lua`。** 别的文件一个都不许碰。

## 代码上限

**180 行代码**（不含注释、空行）。

## 注释

只在"为什么"不显然时写一句。

## 要实现

```lua
plugin.start { id, exe, args, env }  -- -> {id, pid}
plugin.send { id, frame }            -- -> reply
plugin.stop(id)
```

帧：一行一个 JSON。四种 op：`describe` / `call` / `state` / `register` / `next`。
**保留 JSON 不引 CBOR**——任何语言 print 一行就能接上，这是跨语言优势的根本。

## 约定

- Lua：不写全局变量；不 `require` 兄弟模块
- `require "plugin.protocol"`
- `host.*` 已可用：`fs` `proc` `net` `sq` `log` `now` `uuid` `json_encode` `json_decode`

## 交付

`docs/done-plugin-protocol.md` 三行：行数 / 验证 / 没做。

40 步。
