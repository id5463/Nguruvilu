# 任务：从 provider 拆出模型表

## 边界

**只写 `I:
guruvilu-v2\lua/llm/models.lua`。** 别的文件一个都不许碰。

## 代码上限

**150 行代码**（不含注释、空行）。

## 注释

只在"为什么"不显然时写一句。

## 要实现

`llm/provider.lua` 现在 185 行。把「模型表从哪来」拆出来：

```lua
models.resolve(name)         -- -> {api, base_url, env_keys, window}
models.default()             -- -> 默认模型名
```

**只写这个新文件，不改原文件。**

## 约定

- Lua：不写全局变量；不 `require` 兄弟模块
- `require "llm.models"`
- `host.*` 已可用：`fs` `proc` `net` `sq` `log` `now` `uuid` `json_encode` `json_decode`

## 交付

`docs/done-split-provider.md` 三行：行数 / 验证 / 没做。

40 步。
