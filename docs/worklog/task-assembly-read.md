# 任务：读装配清单

## 边界

**只写 `I:
guruvilu-v2\lua/assembly/read.lua`。** 别的文件一个都不许碰。

## 代码上限

**150 行代码**（不含注释、空行）。

## 注释

只在"为什么"不显然时写一句。

## 要实现

```lua
assembly.read(path)  -- -> {version, name, defaults, stages}
```

YAML 子集：只支持 `key: value`、缩进、列表 `- `。**不引 YAML 库**，自己解析这个子集。

## 约定

- Lua：不写全局变量；不 `require` 兄弟模块
- `require "assembly.read"`
- `host.*` 已可用：`fs` `proc` `net` `sq` `log` `now` `uuid` `json_encode` `json_decode`

## 交付

`docs/done-assembly-read.md` 三行：行数 / 验证 / 没做。

40 步。
