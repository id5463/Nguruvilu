# 任务：工具表

## 边界

**只写 `I:
guruvilu-v2\lua/tools/registry.lua`。** 别的文件一个都不许碰。

## 代码上限

**150 行代码**（不含注释、空行）。

## 注释要求

只在"为什么"不显然时写一句。不写散文，不解释"做了什么"。

## 要实现

```lua
tools.register(def)        -- def = {name, description, schema, handler}
tools.call(name, args, ctx) -- -> {text, images, ok}
tools.names()              -- -> {name1, ...}
tools.schemas()            -- -> 请求体里的 tools 数组
```

名字冲突默认大声失败（不是静默覆盖）。

## 约定

- Lua：不写全局变量；不 `require` 兄弟模块（需要的东西用参数传）
- 文件是 `lua/tools/registry.lua`，`require "tools.registry"`
- `host.fs` / `host.proc` / `host.net` / `host.sq` 已经能用，直接调

## 交付

`docs/done-tools-registry.md` 三行：

```
行数: 代码 X / 注释 Y
验证: 跑了什么、看到什么（没法跑写"未运行"）
没做: 哪些没做
```

40 步。
