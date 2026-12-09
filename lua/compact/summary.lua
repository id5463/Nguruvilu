-- 摘要：把一段历史变成给下一个模型的交接单。
--
-- 请求只有一条 user 消息（转写 + 指令），不是把历史重放成对话：重放的
-- tool_calls 会拖着它们的 schema 和结果一起进请求，而摘要只需要"发生过什么"。

local M = {}

-- 沿用 codex 的四条而不是固定模板：模板会让模型为每个空小节写一个 "(none)"，
-- 而那正是摘要该省下的输出。收尾那句是必须的——这一回合唯一的产出是文本。
local INSTRUCTION = [[
You are performing a CONTEXT CHECKPOINT COMPACTION. Create a handoff summary for another LLM that will resume the task.

Include:
- Current progress and key decisions made
- Important context, constraints, or user preferences
- What remains to be done (clear next steps)
- Any critical data, examples, or references needed to continue

Be concise, structured, and focused on helping the next LLM seamlessly continue the work. Preserve exact paths, commands, identifiers and numbers. Do not call any tools; reply with the summary only.]]

-- 单条消息的字节上限。压缩恰恰发生在历史快满时，把一条 5 MB 的 bash 回显原样
-- 送过去等于换一个方式溢出。
local DEFAULT_MESSAGE_CHARS = 6000

-- 按字节截会切碎多字节字符，模型读到的是乱码；所以返回的是"下一个字符首字节
-- 之前"的位置，切哪一边都不会落在字符中间。
local function boundary(text, at)
  at = math.min(math.max(at, 0), #text)
  while at < #text and text:byte(at + 1) >= 0x80 and text:byte(at + 1) < 0xC0 do
    at = at + 1
  end
  return at
end

-- 头 2/3 尾 1/3：命令和它们的结论各在两头，中间的多半是重复的输出。
local function clip(text, limit)
  if limit <= 0 or #text <= limit then return text end
  local head = boundary(text, math.floor(limit * 2 / 3))
  local tail = boundary(text, #text - math.floor(limit / 3)) + 1
  if tail > #text then return text:sub(1, head) end
  return ("%s\n…（省略 %d 字节）…\n%s"):format(
    text:sub(1, head), tail - head - 1, text:sub(tail)
  )
end

local function text_of(content)
  if type(content) == "string" then return content end
  if type(content) ~= "table" then return "" end
  local parts = {}
  for _, part in ipairs(content) do
    parts[#parts + 1] = type(part) == "table" and (part.text or "") or tostring(part)
  end
  return table.concat(parts, "\n")
end

-- `arguments` 原样保留：摘要里的命令要能照着复现。
local function call_line(call)
  local fn = type(call["function"]) == "table" and call["function"] or call
  return ("[assistant] called %s(%s)"):format(fn.name or "?", fn.arguments or "{}")
end

local function render(msg, limit, out)
  local role = tostring(msg.role or "?")
  if type(msg.tool_calls) == "table" then
    for _, call in ipairs(msg.tool_calls) do
      if type(call) == "table" then out[#out + 1] = call_line(call) end
    end
  end
  local body = text_of(msg.content)
  if body ~= "" then out[#out + 1] = ("[%s] %s"):format(role, clip(body, limit)) end
  -- 图片是 base64，整段转写会占满窗口却表达不了任何东西，只数一张。
  if type(msg.images) == "table" and #msg.images > 0 then
    out[#out + 1] = ("[%s] （%d 张图片，未转写）"):format(role, #msg.images)
  end
end

local function request_of(messages, model, limit)
  local lines = {}
  for _, msg in ipairs(messages) do
    if type(msg) == "table" then render(msg, limit, lines) end
  end
  if #lines == 0 then return nil end
  return {
    model = model,
    stream = true,
    messages = {
      { role = "user", content = table.concat(lines, "\n") .. "\n\n---\n\n" .. INSTRUCTION },
    },
  }
end

local function model_of(model)
  if type(model) == "table" then model = model.name or model.id end
  if type(model) ~= "string" or model == "" then error("compact.summary: 缺 model", 3) end
  return model
end

-- 客户端从参数拿而不是 require：`llm` 可被包换掉，摘要器不该焊死某一个。
local function send(client, request, on_event)
  local stream = type(client) == "table" and client.stream or client
  if type(stream) ~= "function" then
    error("compact.summary: client 必须是 llm.stream 或带 stream 的表", 3)
  end
  return stream(request, on_event)
end

local function collect(client, request)
  local chunks, reason, sidetracked = {}, nil, false
  local done, err = send(client, request, function(event)
    local kind = type(event) == "table" and event.kind or nil
    if kind == "text" then
      chunks[#chunks + 1] = event.delta or ""
    elseif kind == "tool_call" then
      sidetracked = true
    elseif kind == "stop" then
      reason = tostring(event.reason or ""):lower()
    end
    return true
  end)
  if done == nil then return nil, err or "client 没有返回值" end
  return table.concat(chunks), reason, sidetracked
end

-- 有的模型把摘要裹在围栏里；围栏留在历史里只是一个没人会渲染的代码块。
local function accept(reply)
  local trimmed = (reply or ""):match("^%s*(.-)%s*$")
  local fenced = trimmed:match("^```[^\n]*\n(.-)```$")
  if fenced then return (fenced:match("^%s*(.-)%s*$")) end
  return trimmed
end

-- 被截断的、以及去调了工具的回复都不是摘要：写进历史会把答案的一半当成全部。
local function usable(text, reason, sidetracked)
  if sidetracked or accept(text) == "" then return false end
  return not (type(reason) == "string" and reason:find("length", 1, true) ~= nil)
end

--- 生成交接摘要。拿不到可用摘要就抛错，让调用方原样保留历史。
function M.summary(opts)
  if type(opts) ~= "table" then error("compact.summary: 参数必须是表", 2) end
  if type(opts.messages) ~= "table" or #opts.messages == 0 then
    error("compact.summary: 没有可摘要的消息", 2)
  end
  local request = request_of(
    opts.messages,
    model_of(opts.model),
    opts.message_chars or DEFAULT_MESSAGE_CHARS
  )
  if request == nil then error("compact.summary: 这段历史里没有任何可读内容", 2) end

  local attempts = opts.attempts or 2
  local complaint = "一次都没跑"
  for attempt = 1, attempts do
    local text, reason, sidetracked = collect(opts.client, request)
    if text == nil then
      complaint = ("第 %d 次：%s"):format(attempt, tostring(reason))
    elseif usable(text, reason, sidetracked) then
      return accept(text)
    else
      complaint = ("第 %d 次：%d 字节，停止原因 %q"):format(attempt, #text, tostring(reason))
    end
  end
  error(("compact.summary: %d 次都没拿到可用摘要（%s）"):format(attempts, complaint), 2)
end

return M
