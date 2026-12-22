-- Anthropic Messages：拼请求体、发 SSE、翻成内部事件。
--
-- 三处硬差异在这里收口：system 是顶层字段、工具是 tool_use / tool_result 内容块、
-- 流事件多一行 `event:`。历史不落在 Anthropic 形状上（换模型要重写），转换只发生在
-- 发请求的这一刻。

local M = {}

local VERSION = "2023-06-01"
local BASE = "https://api.anthropic.com/v1"
-- max_tokens 在 Anthropic 必填而契约的入参里没有它，缺了整个请求 400。
local MAX_TOKENS = 8192
-- 收尾原因 → 内部词汇（与 OpenAI 的 `finish_reason` 同一套：loop.lua 只认这套词）。
--
-- 不转的话 Anthropic 的 `max_tokens` 会原样流到上层，而 loop.lua 判"输出预算被思考
-- 吃光"时要的是 `length`：截断会被当正常说完，重试也不会降 reasoning_effort。
local STOP_REASONS = {
  end_turn = "stop", stop_sequence = "stop", max_tokens = "length",
  tool_use = "tool_calls", refusal = "stop", model_context_window_exceeded = "length",
}

-- 不认识的收尾原因原样留着：上层拿它打日志（`stop=…`），比一个吞掉的 nil 有用。
local function map_stop(reason)
  if type(reason) ~= "string" or reason == "" then return nil end
  return STOP_REASONS[reason] or reason
end

-- 无参工具也要给空对象 schema：`input_schema: null` 会被拒。
local NO_ARGS = { type = "object", properties = {} }
-- message_start 只报输入、message_delta 只报输出，两边合起来才是一份完整成本。
local USAGE = { input = "input_tokens", output = "output_tokens",
  cached = "cache_read_input_tokens", cache_created = "cache_creation_input_tokens" }

-- 计数可以是 JSON 整数，也可以是网关重新编码过的 `"123"`；`-1` 和 `4.5` 不是计数。
local function count_of(value)
  if type(value) == "string" then value = tonumber(value:match("^%s*(.-)%s*$")) end
  if type(value) == "number" and value >= 0 and value == math.floor(value) then
    return value
  end
end

-- 一次只发这一帧新增的量：上层（`agent.loop`）把 usage 事件相加，而 Anthropic 每帧
-- 发的是累计快照——照抄一遍就把同一份输入记成两倍成本。
local function usage_event(st, usage)
  local event
  for key, name in pairs(USAGE) do
    local value = count_of(usage[name])
    if value then
      st.total[key] = math.max(st.total[key] or 0, value)
      local sent = st.sent[key] or 0
      if value > sent then
        st.sent[key] = value
        event = event or { kind = "usage" }
        event[key] = value - sent
      end
    end
  end
  return event
end

-- 兄弟模块从参数拿：require 会把本文件绑死在装配那一刻的那份上，包换掉就不生效。
local function toolcalls_of(opts)
  local deps = type(opts.deps) == "table" and opts.deps or nil
  local module = (deps and deps.toolcalls) or package.loaded["llm.toolcalls"]
  if module == nil then
    error("anthropic-messages: 缺 llm.toolcalls，请从 opts.deps.toolcalls 传进来", 0)
  end
  return module
end

-- 本地代理端点常常不给 key；发一个空的 `x-api-key` 会被判 401。
local function headers(key)
  local out = {
    { "content-type", "application/json" },
    { "accept", "text/event-stream" },
    { "anthropic-version", VERSION },
  }
  if type(key) == "string" and key ~= "" then out[#out + 1] = { "x-api-key", key } end
  -- 契约 3.2 写的是 map，host/net 现在按 {{name, value}} 读；两种都放，免得一侧改编码就丢鉴权头。
  for _, pair in ipairs(out) do out[pair[1]] = pair[2] end
  return out
end

-- 调用方常常什么都不返回（只负责打印），所以只有显式 false 或 nil, "stop" 才算停。
--
-- 说了停之后一个事件都不再发：用户点的是停止，收尾时补发一条只会让已经收起来的
-- 界面继续画下去。
local function emit(st, event)
  if st.mute then return false end
  local keep, why = st.opts.on_event(event)
  if keep == false or (keep == nil and why == "stop") then
    st.mute = true
    return false
  end
  return true
end

-- 任何形状都收成块数组：裸字符串、单个块、块的数组、{role, content}、它们的列表。
local function blocks(content, out)
  out = out or {}
  if type(content) == "string" then
    if content ~= "" then out[#out + 1] = { type = "text", text = content } end
  elseif type(content) == "table" then
    if content.type then out[#out + 1] = content
    elseif content.content ~= nil then blocks(content.content, out)
    else for _, item in ipairs(content) do blocks(item, out) end end
  end
  return out
end

-- data: URL 走 base64 源，其余走 url 源；Anthropic 不认 OpenAI 的 image_url。
local function image_block(img)
  local url = type(img) == "string" and img or (type(img) == "table" and img.url)
  if type(url) ~= "string" or url == "" then return nil end
  local media, data = url:match("^data:([^;]+);base64,(.*)$")
  if not media then return { type = "image", source = { type = "url", url = url } } end
  return { type = "image", source = { type = "base64", media_type = media, data = data } }
end

-- 历史里的 arguments 是 JSON 字符串，Anthropic 的 input 是对象。
--
-- pcall：`arguments` 是模型自己产出的串，历史上攒下来的偶尔就是坏 JSON（截断、
-- 或老版本拼接 bug 留下的 `{...}{...}`）。没有 pcall 时 host.json_decode 会**抛**，
-- 于是"history 里有一条坏参数"就让整个请求发不出去 —— 而那本该是这一条
-- arguments 的错，报出来是 `不是 JSON 对象`，不是一句内核栈回溯。
local function tool_use(call)
  local ok, input, why = pcall(host.json_decode, call.arguments or "{}")
  if not ok then input, why = nil, input end
  if type(input) ~= "table" then
    error(("anthropic-messages: %s 的 arguments 不是 JSON 对象（%s）"):format(
      tostring(call.name), tostring(why):match("^[^\n]*") or ""), 0)
  end
  return { type = "tool_use", id = call.id, name = call.name, input = input }
end

-- 空内容的消息会让 Anthropic 判整个请求无效；交替要求把同角色的相邻消息并起来。
local function wire_messages(list, sys)
  local out = {}
  for _, msg in ipairs(type(list) == "table" and list or {}) do
    if type(msg) ~= "table" or msg.role == nil then
      error("anthropic-messages: 有消息缺 role", 0)
    end
    local role, parts = "user", nil
    if msg.role == "system" then
      -- Anthropic 的消息里没有 system 角色，只能提到顶层。
      blocks(msg.content, sys)
    elseif msg.role == "tool" then
      -- 工具结果不是 role="tool"：它是 user 消息里的一个 tool_result 块。
      parts = { { type = "tool_result", tool_use_id = msg.tool_call_id, content = msg.content or "" } }
    else
      parts = blocks(msg.content)
      if msg.role == "assistant" then
        role = "assistant"
        for _, call in ipairs(msg.tool_calls or {}) do parts[#parts + 1] = tool_use(call) end
      else
        for _, img in ipairs(msg.images or {}) do parts[#parts + 1] = image_block(img) end
      end
    end
    local last = out[#out]
    if parts and #parts > 0 and last and last.role == role then
      for _, part in ipairs(parts) do last.content[#last.content + 1] = part end
    elseif parts and #parts > 0 then
      out[#out + 1] = { role = role, content = parts }
    end
  end
  return out
end

local function wire_tools(tools)
  local out = {}
  for _, def in ipairs(type(tools) == "table" and tools or {}) do
    local fn = def["function"] or def
    if type(fn.name) ~= "string" or fn.name == "" then
      error("anthropic-messages: 工具有一项没有 name", 0)
    end
    out[#out + 1] = { name = fn.name, description = fn.description,
      input_schema = fn.input_schema or fn.schema or fn.parameters or NO_ARGS }
  end
  return #out > 0 and out or nil
end

local function add_text(st, kind, text)
  if type(text) ~= "string" or text == "" then return true end
  local buf = kind == "text" and st.text or st.thinking
  buf[#buf + 1] = text
  return emit(st, { kind = kind, delta = text })
end

-- 脏 arguments 不能把整轮搞死：网关断流会让 `partial_json` 拼出半截 JSON，
-- 而 loop.lua 的 `arguments_of` 拿到坏串时只补一条 ok=false 的 tool 结果继续走。
-- 这里再兜一层是防"发出去之前就崩"——直通 `{}` 让模型看得到"参数没拼出来"，
-- 比整轮失败可恢复得多。
local function valid_arguments(text)
  if type(text) ~= "string" or text == "" then return "{}" end
  local ok, parsed = pcall(host.json_decode, text)
  if ok and type(parsed) == "table" then return text end
  return "{}"
end

-- message_delta 和 message_stop 各会收束一次；再发一遍会让上层把收尾跑两次。
local function finish(st)
  if st.stopped then return true end
  st.stopped = true
  st.calls = st.toolcalls.finish(st.acc)
  for i, call in ipairs(st.calls) do
    -- 事件和返回值必须是同一份：只改事件会让上层（turn.calls）拿到的还是坏串，
    -- 而它下一步就是 json_decode。
    call.arguments = valid_arguments(call.arguments)
    emit(st, { kind = "tool_call", index = i - 1, id = call.id, name = call.name,
      arguments = call.arguments })
  end
  return emit(st, { kind = "stop", reason = st.reason })
end

local function handle(st, frame)
  local data = type(frame.data) == "string" and frame.data:match("^%s*(.-)%s*$") or ""
  -- 空 data 行是代理/网关插的 keepalive（sse.lua 一样跳过）：它不是坏帧，
  -- 当坏帧处理会让一次本可成功的请求在 keepalive 上当场判死。
  if data == "" then return true end
  if data == "[DONE]" then return finish(st) end
  -- pcall：JSON 坏掉时 host.json_decode 是抛而不是返回 nil（同 sse.lua 那条）。
  -- 网关吐半截帧 / HTML 404 页时不该让整个回合崩掉，而该落成一条可读的失败。
  local ok, parsed, why = pcall(host.json_decode, data)
  if not ok then parsed, why = nil, parsed end
  if type(parsed) ~= "table" then
    -- 宿主抛的错带整段栈回溯，只要第一行（"哪一行第几列"），否则一条帧错误
    -- 会变成十几行栈。
    st.failure = ("anthropic-messages: 这一帧解不成 JSON（%s）：%s"):format(
      tostring(why):match("^[^\n]*") or "", data:sub(1, 200))
    return false
  end
  -- 有的网关不发 `event:` 行，事件名只能看 payload 自己的 type。
  local kind = parsed.type or frame.event
  local delta, block = parsed.delta or {}, parsed.content_block or {}
  if kind == "error" then
    local cause = type(parsed.error) == "table" and parsed.error.message or parsed.error
    st.failure = tostring(cause or "提供商在流里报了一个错，但没说是什么")
    return false
  elseif kind == "message_stop" then
    return finish(st)
  elseif kind == "message_start" or kind == "message_delta" then
    -- 内部词汇（`length` / `tool_calls`），loop.lua 按它判"输出预算被思考吃光"。
    st.reason = map_stop(delta.stop_reason) or st.reason
    local usage = (kind == "message_start" and parsed.message or parsed).usage or {}
    local event = usage_event(st, usage)
    if event then
      if not emit(st, event) then return false end
    end
    -- 有了收尾理由就是最后一帧：有的网关不发 message_stop 也不关连接，
    -- 继续读只会在这里等到空闲超时。
    if type(st.reason) == "string" and st.reason ~= "" then return finish(st) end
    return true
  elseif kind == "content_block_start" and block.type == "tool_use" then
    -- id 和名字只在起始块出现一次，参数靠后面 input_json_delta 的碎片拼。
    st.toolcalls.push(st.acc, { index = parsed.index, id = block.id, ["function"] = { name = block.name } })
    return true
  elseif kind == "content_block_start" then
    return add_text(st, block.type == "thinking" and "thinking" or "text", block.thinking or block.text)
  elseif kind == "content_block_delta" and delta.type == "input_json_delta" then
    if type(delta.partial_json) == "string" then
      st.toolcalls.push(st.acc, { index = parsed.index, ["function"] = { arguments = delta.partial_json } })
    end
    return true
  elseif kind == "content_block_delta" then
    return add_text(st, delta.type == "thinking_delta" and "thinking" or "text", delta.thinking or delta.text)
  end
  -- signature_delta / citations_delta 不进内部事件：内部形状里没有它们的去处。
  return true
end

--- 发起一次流式请求，边收边把事件交给 `opts.on_event`。
---
--- -> { status, text, thinking, tool_calls, usage, stop } | nil, 原因
function M.stream(opts)
  if type(opts) ~= "table" or type(opts.on_event) ~= "function"
    or type(opts.model) ~= "string" or opts.model == "" then
    error("anthropic-messages: 需要 {model, on_event}", 2)
  end
  local st = { opts = opts, toolcalls = toolcalls_of(opts), acc = {}, text = {}, thinking = {},
    usage = {}, total = {}, sent = {} }
  local body, sys = { model = opts.model, stream = true }, {}
  -- `max_tokens` 在 Anthropic 是必填，而且**不收 0**：`tonumber(0)` 是真值，`or`
  -- 不会落到默认值，于是设置里写了 0（"不封顶"的直觉写法）发出的就是
  -- `"max_tokens": 0` → HTTP 400。别的协议那边 `> 0` 才发，这条规矩在这里也得守：
  -- 不是正数就当没给，落回默认。
  local asked = tonumber(opts.max_tokens)
  body.max_tokens = asked and asked > 0 and math.floor(asked) or MAX_TOKENS
  blocks(opts.system, sys)
  body.messages = wire_messages(opts.messages, sys)
  body.system = #sys > 0 and sys or nil
  body.tools = wire_tools(opts.tools)
  -- 不给 tool_choice 时语义上是 auto，写出来才不依赖端点的默认值。
  if body.tools then body.tool_choice = { type = "auto" } end

  -- base_url 可以只写到 /v1，也可以已经是完整路径；再拼一次是 404。
  local base = ((type(opts.base_url) == "string" and opts.base_url ~= "") and opts.base_url or BASE)
    :gsub("/+$", "")
  local net = type(opts.deps) == "table" and opts.deps.net or host.net
  local result, err = net.stream({
    url = base:find("/messages$") and base or base .. "/messages",
    method = "POST",
    headers = headers(opts.key),
    body = host.json_encode(body),
    timeout = opts.timeout,
    idle_timeout = opts.idle_timeout,
    on_event = function(frame)
      -- 已经收过尾的帧不该再往下读：Rust 那头对每一帧都一样处理，不知道这条响应
      -- 已经说完了，会继续等 socket 一直到空闲超时才放手。
      if st.stopped then return false end
      -- `false` 是 Rust 那边唯一认的停信号；`nil, "stop"` 传到它就只剩"继续"。
      local keep = handle(st, frame)
      if st.stopped then return false end
      return keep and true or false
    end,
  })
  if result == nil then return nil, "anthropic-messages: " .. tostring(err) end
  if st.failure then return nil, st.failure end
  -- 不发 message_stop 就断连的网关会让上层永远等不到结束，这里补一次。
  finish(st)
  -- host.net.stream 回的是状态码本身（数字），不是 {status=...}：读字段会当场崩。
  return {
    status = type(result) == "table" and result.status or result,
    text = table.concat(st.text),
    thinking = table.concat(st.thinking),
    tool_calls = st.calls or {},
    usage = st.total,
    stop = st.reason,
  }
end

setmetatable(M, {
  __call = function(_, opts)
    return M.stream(opts)
  end,
})

return M
