# 任务：写 `lua/dispatch.lua`

## 你的边界

**只写一个文件：`I:\nguruvilu-v2\lua\dispatch.lua`**

不许碰：`lua/init.lua`、`docs/契约.md`、`host/` 下任何文件、别的 `lua/*.lua`。

## 必读

`I:\nguruvilu-v2\docs\契约.md` 的**第五节 5.1**。

## 要做到的

```lua
local dispatch = require "dispatch"

dispatch.register(name, handler)   -- 插链头；handler(args, next) -> result
dispatch.call(name, args)          -- -> result | nil, err
dispatch.names()                   -- -> { name1, name2, ... }
```

`handler` 签名：`function(args: table, next: function) -> result`

`next(layer, args)` 调下一层，返回它的结果。`next(1, args)` 是"回退到内核默认"。

## 语义要求（这是全部价值所在）

1. **`register` 插链头** —— 后注册的先跑。这是"包能覆盖内核"的机制，写错就没意义了。
2. **`call` 从第 0 层开始** —— 链头。
3. **`next(layer)` 调第 `layer` 层**。层号从 1 开始（`next(1)` = 链里第二条，也就是内核默认）。
4. **同名注册多次形成链**，不是一个覆盖一个。
5. **`names()` 返回所有注册过的名字**，顺序无所谓但要稳定（排序一下）。
6. `call` 一个不存在的名字返回 `nil, "no route <name>"`。

## 必须支持的场景

```lua
-- 内核注册默认实现
dispatch.register("session.append", kernel_append)

-- 包注册覆盖
dispatch.register("session.append", function(args, next)
  if args.dry_run then return { ok = true } end
  return next(1, args)      -- 放行到内核默认
end)

-- 调用：先走包，包放行再走内核
dispatch.call("session.append", { id = "x", messages = {} })
```

## 硬性要求

1. **不加锁**。Lua 单线程，加了是噪音。
2. **链用数组存，`register` 用 `table.insert(chain, 1, handler)`**，这是插头部。
3. **`next` 用一个闭包捕获名字和链**，不要用全局变量。
4. **`next` 越界**（`layer` 大于链长）返回 `nil, "no layer N for <name>"`。
5. 每个函数上面写**为什么**。
6. 不许把 `handlers` 表暴露出去——只暴露那三个函数。

## 交付报告

写在 `I:\nguruvilu-v2\docs\done-dispatch.md`：

```
- 文件：lua/dispatch.lua（多少行）
- 导出：三个函数
- 验证：你在哪里跑的、跑了什么、看到什么
- 没做：哪些没做
```

## 怎么验证

写一个 `lua/` 下的临时测试脚本**在 `I:\nguruvilu-v2\tmp\` 目录里**（不是 `lua/`），跑：

```
cd I:\nguruvilu-v2
mkdir -p tmp
# 写 tmp/test_dispatch.lua
target\debug\ngu.exe 用不了（init.lua 会报缺模块），所以直接用一个最小宿主：
```

**更方便的办法**：如果你这台机器上有 `lua` 命令就用它；没有的话写成 `tmp/test_dispatch.lua`，
然后用 `target\debug\ngu.exe --hello` 之外的入口——**实际上最简单的是自己写一个最小的 Rust 测试**，
但那超出你的边界。

**所以：如果没法跑，就在 done-dispatch.md 里明说"未运行验证"，不要假装验证过。**

## 你的步数预算

60 步。
