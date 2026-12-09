# 任务：写 `lua/message.lua`

## 你的边界

**只写一个文件：`I:\nguruvilu-v2\lua\message.lua`**

不许碰：`lua/init.lua`、`lua/dispatch.lua`、`docs/契约.md`、`host/` 下任何文件、别的 `lua/*.lua`。

## 必读

`I:\nguruvilu-v2\docs\契约.md` 的**第五节 5.4**，以及旧实现 `I:\nguruvilu\src\message.rs`（225 行，只读，不许改）。

## 要做到的

```lua
local message = require "message"

message.user(text, images)            -- -> message
message.assistant(text, tool_calls)   -- -> message
message.tool_result(id, name, text)   -- -> message
message.to_wire(messages)             -- 内部形状 -> 请求体形状
message.text(msg)                     -- -> string
message.id(msg)                       -- -> string  稳定 id
```

## 内部形状（这是全部契约）

```lua
{
  id         = "m-<hash>-<序号>",   -- 稳定 id，见下
  role       = "user" | "assistant" | "tool" | "system",
  content    = "文本",
  images     = { { url = "...", detail = "low"|"high" } } | nil,
  tool_calls = { { id = "call_1", name = "bash", arguments = "..." } } | nil,
  tool_call_id = "call_1" | nil,     -- 仅 role="tool" 有
  name       = "bash" | nil,         -- 仅 role="tool" 有
}
```

## 稳定 id（这是关键，很多功能依赖它）

`message.id(msg)` 必须是**内容哈希 + 序号**：

```
id = "m-" .. sha1_hex(role .. content .. (tool_call_id or "")):sub(1,12) .. "-" .. seq
```

`seq` 由一个模块级计数器提供，保证同一进程内不重复。

**为什么要稳定 id**：消息分支（`parentId` + `selectedChildId`）靠它，`tool_calls` 后面插错位置导致 400 的 bug 也靠它修。**哈希不能只算 content** —— 两条内容相同的消息（比如用户连发两次"继续"）必须是不同的 id。

`sha1` **不要引入库**。用 `host` 里已有的东西，如果没有就自己写一个简单的 FNV-1a 32 位哈希（4 字节 hex 也够，冲突概率可接受，注释里说清"这不是密码学哈希"）。

## `to_wire` 的规则

把内部形状转成请求体形状（OpenAI Chat Completions 的形状，因为这最通用）：

```lua
-- role = "assistant" 且有 tool_calls
{ role = "assistant", content = text_or_nil, tool_calls = { {id, type="function", function={name, arguments}} } }

-- role = "tool"
{ role = "tool", tool_call_id = id, content = text }

-- role = "user" 有图片
{ role = "user", content = { {type="text", text="..."}, {type="image_url", image_url={url="..."}} } }

-- 其余
{ role = role, content = text }
```

**注意 `content` 为 nil 时不要写成空字符串** —— OpenAI 兼容接口对 `assistant` 消息带 `tool_calls` 时 `content` 为 `null` 是允许的，写成 `""` 有些端点会拒绝。

## 硬性要求

1. **不写全局变量。** 计数器用 `local` + 闭包。
2. **`images` 为 nil 或空表时不要写进消息**，省掉下游的判断。
3. `to_wire` 遍历数组，返回新数组，**不改原消息**。
4. 每个函数上面写**为什么**。
5. 如果 `host.fs` 之类还没实现，**不要依赖它**。这个模块应该只依赖 Lua 本身。

## 交付报告

写在 `I:\nguruvilu-v2\docs\done-message.md`：

```
- 文件：lua/message.lua（多少行）
- 导出：哪些函数
- 验证：跑了什么、看到什么（没法跑就明说）
- 没做：哪些没做
```

## 你的步数预算

60 步。
