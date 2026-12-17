# 任务：从 context/build 拆出注入源

## 边界

**只写 `I:
guruvilu-v2\lua/context/sources.lua`。** 别的文件一个都不许碰。

## 代码上限

**180 行代码**（不含注释、空行）。

## 注释

只在"为什么"不显然时写一句。

## 要实现

`context/build.lua` 现在 206 行。把「各个注入源怎么取值」拆出来：

```lua
context.sources.all(settings, prompt)  -- -> {{name, text, priority}}
```

人格、任务条、技能目录、注入规则各一个函数，`all` 把它们收齐。
**只写这个新文件，不改原文件。**

## 约定

- Lua：不写全局变量；不 `require` 兄弟模块
- `require "context.sources"`
- `host.*` 已可用：`fs` `proc` `net` `sq` `log` `now` `uuid` `json_encode` `json_decode`

## 交付

`docs/done-split-context.md` 三行：行数 / 验证 / 没做。

40 步。
