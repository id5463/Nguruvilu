# 任务：清单 → 有序步骤

## 边界

**只写 `I:
guruvilu-v2\lua/assembly/plan.lua`。** 别的文件一个都不许碰。

## 代码上限

**150 行代码**（不含注释、空行）。

## 注释

只在"为什么"不显然时写一句。

## 要实现

```lua
assembly.plan(manifest)  -- -> {{kind="plugin"|"mcp"|"skill", id, source, config}}
```

按 `stages` 顺序展开，处理 `defaults.scope` 和 `on_failure`。

## 约定

- Lua：不写全局变量；不 `require` 兄弟模块
- `require "assembly.plan"`
- `host.*` 已可用：`fs` `proc` `net` `sq` `log` `now` `uuid` `json_encode` `json_decode`

## 交付

`docs/done-assembly-plan.md` 三行：行数 / 验证 / 没做。

40 步。
