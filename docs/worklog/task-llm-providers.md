# 任务：各家声明表

## 边界

**只写 `I:
guruvilu-v2\lua/llm/providers.lua`。** 别的文件一个都不许碰。

## 代码上限

**150 行代码**（不含注释、空行）。

## 注释要求

只在"为什么"不显然时写一句。不写散文，不解释"做了什么"。

## 要实现

```lua
providers.get(name)  -- -> { id, name, base_url, env_keys, api, models }
providers.list()     -- -> { name1, ... }
```

一家约 8 行：`openai` `deepseek` `anthropic` `google` `groq` `xai` `mistral` `together` `azure`。
`env_keys` 是数组，按顺序试。

## 约定

- Lua：不写全局变量；不 `require` 兄弟模块（需要的东西用参数传）
- 文件是 `lua/llm/providers.lua`，`require "llm.providers"`
- `host.fs` / `host.proc` / `host.net` / `host.sq` 已经能用，直接调

## 交付

`docs/done-llm-providers.md` 三行：

```
行数: 代码 X / 注释 Y
验证: 跑了什么、看到什么（没法跑写"未运行"）
没做: 哪些没做
```

40 步。
