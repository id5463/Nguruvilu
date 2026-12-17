# 任务：写 `lua/settings.lua`

## 边界

**只写 `I:\nguruvilu-v2\lua\settings.lua`。** 别的文件一个都不许碰。

## 必读

`docs/契约.md` 第五节。旧实现 `I:\nguruvilu\src\settings\`（只读）。

## 要做到的

```lua
local settings = require "settings"

settings.load(home)              -- 读盘，返回表
settings.read(key)               -- "a.b.c" -> value | nil
settings.write(key, value)       -- 写盘 + 更新内存，返回 true | nil, err
settings.path()                  -- -> string
settings.effective()             -- 合并后的设置（优先级见下）
```

## 优先级（从高到低）

命令行参数 > 包提供的 > 文件 > 内置默认

## 立刻生效 vs 要 renew（必须区分）

```lua
-- 这些改了下一步就用
IMMEDIATE = { "model", "max_output_tokens", "base_url", "reasoning_effort" }
-- 这些改了要 agent.renew 才生效（回合冻结）
DEFERRED  = { "tools", "skill_mode", "packs" }
```

`write` 返回 `true` 还是 `true, "deferred"` 让调用方知道要不要 renew。

## 硬性要求

1. **读写只用 `host.fs`**，不直接碰文件系统。
2. **写盘必须原子**（`host.fs.write` 已经是原子的）。
3. **不认识的键要保留**，不许在写回时丢掉（旧版注释写了：`deny_unknown_fields` 曾经让每个旧包都加载不了）。
4. JSON 用 `host.json_decode` / `host.json_encode`。
5. 代码控制在 200 行以内（不含注释）。别写废话。

## 交付

`docs/done-settings.md`：文件行数（代码/注释分开报）、导出、验证、没做。

60 步。
