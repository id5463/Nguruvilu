# 任务：应用包携带的内容

## 边界

**只写 `I:
guruvilu-v2\lua/pack/content.lua`。** 别的文件一个都不许碰。

## 代码上限

**180 行代码**（不含注释、空行）。

## 注释

只在"为什么"不显然时写一句。

## 要实现

```lua
pack.content.apply { pack, session }  -- -> {persona, routes, look, injections}
```

人格进 `context`，模型路由进 `llm`，外观进 `ui`，注入规则进 `context`。
**不直接改全局状态，返回给调用方装。**

## 约定

- Lua：不写全局变量；不 `require` 兄弟模块
- `require "pack.content"`
- `host.*` 已可用：`fs` `proc` `net` `sq` `log` `now` `uuid` `json_encode` `json_decode`

## 交付

`docs/done-pack-content.md` 三行：行数 / 验证 / 没做。

40 步。
