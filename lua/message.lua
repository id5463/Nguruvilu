-- 消息：会话里唯一的、与厂商无关的形状。
--
-- # 为什么消息要有一个中立形状
--
-- 历史一旦绑定到某个厂商的请求体形状，换模型就得重写整段历史。所以消息在
-- 进程里只活在这一个形状里（role/content/images/tool_calls/...），转成
-- OpenAI Chat Completions 的请求体只发生在发请求的那一刻，见 `to_wire`。
--
-- # 为什么每条消息要带稳定 id
--
-- 两个功能靠它：
--   * 消息分支 —— `parentId` + `selectedChildId` 指向的是 id，不是下标；
--   * 按 id 插回位置 —— `tool_calls` 后面插错位置会让 OpenAI 兼容接口回 400，
--     修法是"按 id 找到该在哪，而不是按位置猜"。
--
-- id 是"内容哈希 + 序号"，不是"内容哈希"：用户连发两次"继续"是两条不同的
-- 消息，只算内容会让它们撞成一个 id。
--
-- # 依赖
--
-- 只用 Lua 本身。`host.fs` 之类还没实现，这个模块不该等它们。

local M = {}

-- 序号计数器。放在 `local` + 闭包里而不是全局变量：全局变量会被包、被
-- `dofile` 的重复加载、被别处的同名变量悄悄改掉，而 id 的唯一性不允许这样。
local function make_counter()
  local last = 0
  return function()
    last = last + 1
    return last
  end
end

local next_seq = make_counter()

-- FNV-1a 32 位。**这不是密码学哈希**，只用来把内容压成一小段定长前缀；
-- 唯一性由后面的序号保证，所以 32 位的碰撞概率在这里可以接受，而引入一个
-- sha1 实现（或在 Lua 里手写 sha1）换来的只是更长的前缀，不值。
local FNV_OFFSET = 0x811c9dc5
local FNV_PRIME = 0x01000193

local function fnv1a32(text)
  local hash = FNV_OFFSET
  for i = 1, #text do
    hash = hash ~ text:byte(i)
    hash = (hash * FNV_PRIME) & 0xFFFFFFFF
  end
  return ("%08x"):format(hash)
end

--- 生成一条消息的 id：内容哈希 + 本进程内递增的序号。
---
--- 哈希的输入是 role/content/tool_call_id 三者的拼接，而不是只有 content：
--- 空文本的工具调用和空文本的助手回复是两条不同的消息，只算 content 会让
--- 它们在分支里分不清。
local function make_id(role, content, tool_call_id)
  local digest = fnv1a32(
    (role or "") .. (content or "") .. (tool_call_id or "")
  )
  -- 契约写的是 `sha1_hex(...):sub(1, 12)`。FNV-1a 32 位只有 8 个 hex 字符，
  -- 这里保留 `sub(1, 12)` 的形状（对 8 字符是恒等），换成 sha1 时不用改这行。
  return "m-" .. digest:sub(1, 12) .. "-" .. next_seq()
end

--- 把 images 收成契约里的形状，空表变 nil。
---
--- 空表变 nil 是为了让下游（`to_wire`、会话落盘、前端）不必判断"有图片吗"
--- 的两种空；"没有图片"在消息里只有一种写法：字段不存在。
local function normalize_images(images)
  if type(images) ~= "table" then
    return nil
  end
  local out = {}
  for _, img in ipairs(images) do
    -- 裸字符串当 url 的简写：调用方手里常常只有一个 url，让它自己包一层
    -- 表只是噪音。
    if type(img) == "string" then
      out[#out + 1] = { url = img }
    elseif type(img) == "table" and (img.url or img.file_id or img.file_data) then
      -- 三种形态都留：url（image_url）、file_id（DeepSeek Files API）、file_data（内联文件块）。
      out[#out + 1] = { url = img.url, detail = img.detail,
        file_id = img.file_id, file_data = img.file_data, filename = img.filename }
    end
    -- 没有 url 的附件直接丢掉：一个缺 url 的 image_url 会让整个请求 400，
    -- 而它本来也表达不了任何东西。
  end
  if #out == 0 then
    return nil
  end
  return out
end

--- 把 tool_calls 收成契约里的形状，空表变 nil。
---
--- `arguments` 保持字符串：流式响应给过来的就是碎片字符串，解析留到真正执行
--- 工具的那一刻（见旧实现 `message.rs` 里的说明）。nil 补成 "{}"，因为有些
--- 端点会拒绝 `arguments: null`。
local function normalize_tool_calls(tool_calls)
  if type(tool_calls) ~= "table" then
    return nil
  end
  local out = {}
  for _, call in ipairs(tool_calls) do
    if type(call) == "table" then
      out[#out + 1] = {
        id = call.id,
        name = call.name,
        arguments = call.arguments or "{}",
      }
    end
  end
  if #out == 0 then
    return nil
  end
  return out
end

--- 一条用户消息。`images` 是图片到达模型的唯一途径。
---
--- 为什么图片只能挂在用户消息上：OpenAI 格式把 tool 消息的 content 限制成
--- 纯文本，所以工具产出的图片由 `agent` 放在工具结果之后的一条用户消息里。
function M.user(text, images)
  local content = text or ""
  local msg = {
    id = make_id("user", content, nil),
    role = "user",
    content = content,
  }
  msg.images = normalize_images(images)
  return msg
end

--- 一条系统消息。
---
--- 契约 5.4 没列它，但内部形状里 `role = "system"` 是合法的，而且注入的
--- 片段（缓存前缀要稳定时插在历史中间）需要一个构造入口，手写表容易漏 id。
function M.system(text)
  local content = text or ""
  return {
    id = make_id("system", content, nil),
    role = "system",
    content = content,
  }
end

--- 一条助手消息，可能带工具调用。
---
--- `text` 为 nil 表示"只有工具调用、没有话"。这里额外把"空字符串 + 有工具
--- 调用"也收成 nil：有些 OpenAI 兼容端点在 `tool_calls` 存在时不接受
--- `content = ""`，只接受 `null`，而流式响应很容易给出一个空文本。
function M.assistant(text, tool_calls, reasoning)
  local calls = normalize_tool_calls(tool_calls)
  local content = text
  if calls then
    if content == nil or content == "" then
      content = nil
    end
  else
    content = content or ""
  end
  local msg = {
    id = make_id("assistant", content, nil),
    role = "assistant",
    content = content,
  }
  msg.tool_calls = calls
  -- 思考也落盘：不存的话，重新打开老会话就看不到当时的思考块了。
  -- 只当它是非空字符串时才写这个字段，历史文件的形状对老代码仍然兼容。
  if type(reasoning) == "string" and reasoning ~= "" then
    msg.reasoning = reasoning
  end
  return msg
end

--- 一条工具结果消息，回答 `id` 那次调用。
---
--- 带上 `name` 是为了给人看的记录（会话落盘后的可读性），不发给模型：
--- 请求体里只需要 `tool_call_id`，模型知道自己在等哪个结果。
function M.tool_result(id, name, text)
  local content = text or ""
  return {
    id = make_id("tool", content, id),
    role = "tool",
    content = content,
    tool_call_id = id,
    name = name,
  }
end

--- 文本内容，没有就是空字符串。
---
--- 调用方（UI、搜索、压缩）几乎总是要一段字符串而不是 nil，所以在这里
--- 收口，免得每一处都写 `msg.content or ""`。
function M.text(msg)
  if type(msg) ~= "table" then
    return ""
  end
  return msg.content or ""
end

--- 取一条消息的稳定 id；没有就现在算出来并写回去。
---
--- 为什么写回去：id 里带序号，同一条消息算两次会得到两个不同 id，分支就断
--- 了。写回让"没有 id 的消息"（从 JSONL 读回来、或别处手写的表）也只算一次。
function M.id(msg)
  if type(msg) ~= "table" then
    return ""
  end
  if msg.id == nil then
    msg.id = make_id(msg.role, msg.content, msg.tool_call_id)
  end
  return msg.id
end

--- 一条消息转成请求体里的那一项。
---
--- 规则就是契约 5.4 的四条，细节都在注释里。`content` 该是 nil 的时候绝不
--- 写成 ""：`assistant` 带 `tool_calls` 时 `null` 是允许的，`""` 有些端点会拒。
local function to_wire_one(msg)
  local role = msg.role
  local content = msg.content

  if role == "assistant" then
    local calls = msg.tool_calls
    if calls and #calls > 0 then
      local wire_calls = {}
      for i, call in ipairs(calls) do
        wire_calls[i] = {
          id = call.id,
          type = "function",
          -- `function` 是 Lua 的保留字，只能写成 `["function"]`。
          ["function"] = { name = call.name, arguments = call.arguments },
        }
      end
      local out = { role = "assistant", content = content, tool_calls = wire_calls }
      -- 空字符串同样是"没有话说"，和 nil 一样省掉，理由见上。
      if out.content == "" then
        out.content = nil
      end
      return out
    end
    return { role = "assistant", content = content or "" }
  end

  if role == "tool" then
    -- 请求体里不需要 `name`：`tool_call_id` 已经把它和那次调用对上了。
    return { role = "tool", tool_call_id = msg.tool_call_id, content = content or "" }
  end

  local images = msg.images
  if role == "user" and images and #images > 0 then
    local parts = {}
    -- 空的 text part 不发：一张只有图的用户消息不该附带一段空文本，
    -- 有些端点会因此判请求无效。
    if content and content ~= "" then
      parts[#parts + 1] = { type = "text", text = content }
    end
    for _, img in ipairs(images) do
      local image_url = { url = img.url }
      if img.detail then
        image_url.detail = img.detail
      end
      parts[#parts + 1] = { type = "image_url", image_url = image_url }
    end
    return { role = "user", content = parts }
  end

  return { role = role, content = content or "" }
end

--- 把内部形状的一串消息转成请求体的一串消息。
---
--- 返回新表、不改原消息：同一条历史会被不同模型、不同上下文预算反复处理，
--- 任何一次就地改写都会污染下一家厂商看到的输入。
function M.to_wire(messages)
  local out = {}
  if type(messages) ~= "table" then
    return out
  end
  for i, msg in ipairs(messages) do
    if type(msg) == "table" and msg.role then
      out[i] = to_wire_one(msg)
    end
  end
  return out
end

return M
