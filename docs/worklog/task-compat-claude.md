# 任务：读 .claude 目录

## 边界

**只写 `I:
guruvilu-v2\lua/compat/claude.lua`。** 别的文件一个都不许碰。

## 代码上限

**180 行代码**（不含注释、空行）。

## 注释

只在"为什么"不显然时写一句。

## 要实现

```lua
compat.claude.detect(dir)   -- -> boolean
compat.claude.read(dir)     -- -> {skills={}, commands={}, agents={}}
```

读 `.claude/skills/*/SKILL.md`、`commands/*.md`、`agents/*.md`。
**SKILL.md 格式和我们一样，几乎零转换。**

## 约定

- Lua：不写全局变量；不 `require` 兄弟模块
- `require "compat.claude"`
- `host.*` 已可用：`fs` `proc` `net` `sq` `log` `now` `uuid` `json_encode` `json_decode`

## 交付

`docs/done-compat-claude.md` 三行：行数 / 验证 / 没做。

40 步。
