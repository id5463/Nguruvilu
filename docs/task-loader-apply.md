# 任务：按步骤装载

## 边界

**只写 `I:
guruvilu-v2\lua/loader/apply.lua`。** 别的文件一个都不许碰。

## 代码上限

**180 行代码**（不含注释、空行）。

## 注释

只在"为什么"不显然时写一句。

## 要实现

```lua
loader.apply(plan)  -- -> {{id, ok, error}}
```

一步失败按 `on_failure` 策略：`skip` 继续、`fail` 中止。
**失败要说出是哪个包哪一步**，不许静默跳过。

## 约定

- Lua：不写全局变量；不 `require` 兄弟模块
- `require "loader.apply"`
- `host.*` 已可用：`fs` `proc` `net` `sq` `log` `now` `uuid` `json_encode` `json_decode`

## 交付

`docs/done-loader-apply.md` 三行：行数 / 验证 / 没做。

40 步。
