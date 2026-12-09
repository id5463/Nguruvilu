# 任务：写 `lua/session.lua`

## 边界

**只写 `I:\nguruvilu-v2\lua\session.lua`。** 别的文件一个都不许碰。

## 必读

`docs/契约.md` 第五节 5.3 和第十节（跨会话读）。旧实现 `I:\nguruvilu\src\session\`（只读）。

## 要做到的

```lua
local session = require "session"

session.new { model }                              -- -> session
session.append(s, messages)                        -- -> true | nil, err
session.load(id)                                   -- -> session（完整）
session.list()                                     -- -> { {id,title,messages,running,updated_at} }
session.read(id, {from,count,around,grep})         -- -> {id,total,from,messages}
session.search(query, {limit,scope})               -- -> { {session,idx,role,snippet} }
```

## 存储

一个会话一个文件：`<home>/sessions/<id>.jsonl`，append-only，一行一条 JSON。

- 第一行是 header：`{"type":"header","id":...,"created_at":...,"model":...}`
- 之后每行一条消息，或者一条 injection/stats 记录（`{"type":"injection",...}`）

## 三条硬规矩

**1. 读只读完整行。** 文件末尾没有换行符的那一行必须**丢掉**。理由：正在跑的会话写一半会被读到，半行 JSON 解析不了。用 `host.fs.read_lines`（它已经保证这点）。

**2. `read` 必须能切。** 有一条会话 7,299 条消息，整个读进上下文等于烧钱。支持：
- `{from=120, count=20}` 读二十条
- `{grep="400"}` 只回命中行
- `{around=msg_id, radius=3}` 读某条前后

**3. `search` 返回位置不返回全文。** 返回 `{session, idx, role, snippet}`，`snippet` 最多 200 字符。模型拿到位置再决定读哪。

## 一定要处理好的旧 bug

旧版有一个 400 错误：`tool_calls` 后面插了 user 消息导致 OpenAI 接口报错。原因是写历史时 tool 结果被 append 到末尾，而不是插在发起它的 assistant 消息后面。

**`append` 必须按 `tool_call_id` 找到对应的 assistant 消息，把 tool 结果插在它后面。** 不是无条件 append。

## 硬性要求

1. 只用 `host.fs`，不直接碰文件系统。
2. `append` 用 `host.fs.append`（追加，不是重写整个文件）。
3. 不实现压缩、不实现分支——那是别的模块的事。**`session.branch` 先不做，在 done 里说明。**
4. 代码控制在 350 行以内（不含注释）。
5. **别写长注释。** 只在"为什么这么做"不显然的地方写一句。不要写散文。

## 交付

`docs/done-session.md`：代码/注释行数分开报、导出、验证、没做。

90 步。
