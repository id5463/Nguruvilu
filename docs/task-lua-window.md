# 任务：模型窗口多大

## 边界

**只写 `I:
guruvilu-v2\lua/window.lua`。** 别的文件一个都不许碰。

## 代码上限

**100 行代码**（不含注释、空行）。超了就是没切好，回去砍。

## 注释要求

**只在"为什么"不显然的地方写一句。** 不要写散文，不要解释"做了什么"（代码自己说）。

## 要实现

```lua
window.of(model)      -- -> number  这个模型的上下文窗口
window.set(model, n)  -- 记住实测到的数字
```

查表 → 没查到用内置默认 → 注释说明数字从哪来（provider 报的优先）。

## 语言约定

- Rust 文件：`use anyhow::{Result, Context};`，错误用 `anyhow`
- Lua 文件：不写全局变量（Lua 5.5 会报错）；不 `require` 兄弟模块
- 文件名 `lua/window.lua`，Lua 里用 `require "window"`

## 交付

写完在 `docs/done-lua-window.md` 里写三行：

```
行数: 代码 X / 注释 Y
验证: 跑了什么命令、看到什么（没法跑就写"未运行"）
没做: 哪些没做
```

## 步数

40 步。跑完 `cargo build` 通过（或者说明需要主代理加什么依赖）。
