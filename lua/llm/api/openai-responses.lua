-- OpenAI Responses API（`/responses`）：拼请求体、发 SSE、翻成内部事件。
--
-- # 形状从哪来
--
-- 参照 OpenAI Codex CLI（`codex-rs/codex-api`）里的实现：
--   · 请求体 `ResponsesApiRequest`：model / stream / input[] / tools / tool_choice /
--     parallel_tool_calls / reasoning / store / include
--   · 事件名（sse/responses.rs 认的那 22 个）：
--       response.output_text.delta             → 正文增量
--       response.reasoning_summary_text.delta  → 思考摘要增量
--       response.reasoning_text.delta          → 思考增量
--       response.output_item.added / .done      → 工具调用（function_call）的头与尾
--       response.function_call_arguments.delta  → 工具参数分片
--       response.completed / .incomplete         → 收尾 + usage
--       response.failed                          → 报错
--
-- 与 Chat Completions 的硬差异：
--   · 历史不是 messages 数组，而是 input 数组（每条自带 type）：
--       消息   {type="message", role, content=[{type="input_text"|"output_text", text}]}
--       调用   {type="function_call", call_id, name, arguments}
--       结果   {type="function_call_output", call_id, output}
--   · 工具声明是扁平的 {type="function", name, description, parameters}
--   · 不用 tool_calls/tool_call_id，用 call_id
--   · thinking 是 reasoning.{effort}（不是 reasoning_effort 顶层键）

local M = {}

local BASE = "https://api.openai.com/v1"

local function dep(opts, name)
  local deps = type(opts.deps) == "table" and opts.deps or nil
  local module = deps and deps[name]
  if module ~= nil then return module end
  module = package.loaded["llm." .. name]
  if module == nil then
    error(("openai-responses: 缺 llm.%s，请从 opts.deps.%s 传进来"):format(name, name), 0)
  end
  return module
end

local function endpoint(base)
  if type(base) ~= "string" or base == "" then
    base = BASE
  end
  local trimmed = (base:gsub("/+$", ""))
  if trimmed:find("/responses$") then return trimmed end
  return trimmed .. "/responses"
end

local function headers(key)
  local out = {
    { "content-type", "application/json" },
    { "accept", "text/event-stream" },
  }
  if type(key) == "string" and key ~= "" then out[#out + 1] = { "authorization", "Bearer " .. key } end
  for _, pair in ipairs(out) do out[pair[1]] = pair[2] end
  return out
end

local function emit(st, event)
  if st.mute then return false end
  local keep, why = st.opts.on_event(event)
  if keep == false or (keep == nil and why == "stop") then
    st.mute = true
    return false
  end
  return true
end

local function add_text(st, kind, text)
  if type(text) ~= "string" or text == "" then return true end
  local buf = kind == "text" and st.text or st.thinking
  buf[#buf + 1] = text
  return emit(st, { kind = kind, delta = text })
end

-- 内部消息（OpenAI 形状）→ Responses 的 input 数组。
local function wire_input(list, system_parts)
  local out = {}
  for _, msg in ipairs(type(list) == "table" and list or {}) do
    if type(msg) == "table" and msg.role ~= nil then
      local content = msg.content
      if msg.role == "system" or msg.role == "developer" then
        if type(content) == "string" and content ~= "" then
          system_parts[#system_parts + 1] = { type = "input_text", text = content }
        end
      elseif msg.role == "tool" then
        out[#out + 1] = { type = "function_call_output", call_id = msg.tool_call_id,
          output = type(content) == "string" and content or "" }
      elseif msg.role == "assistant" then
        local parts = {}
        if type(content) == "string" and content ~= "" then
          parts[#parts + 1] = { type = "output_text", text = content }
        end
        if #parts > 0 then
          out[#out + 1] = { type = "message", role = "assistant", content = parts }
        end
        for _, call in ipairs(type(msg.tool_calls) == "table" and msg.tool_calls or {}) do
          out[#out + 1] = {
            type = "function_call",
            call_id = call.id,
            name = call.name,
            arguments = call.arguments or "{}",
          }
        end
      else
        local parts = {}
        if type(content) == "string" and content ~= "" then
          parts[#parts + 1] = { type = "input_text", text = content }
        elseif type(content) == "table" then
          for _, block in ipairs(content) do
            if type(block) == "table" and type(block.text) == "string" then
              parts[#parts + 1] = { type = "input_text", text = block.text }
            end
          end
        end
        for _, img in ipairs(type(msg.images) == "table" and msg.images or {}) do
          local url = type(img) == "string" and img or (type(img) == "table" and img.url)
          if type(url) == "string" and url ~= "" then
            local part = { type = "input_image", image_url = url }
            if type(img) == "table" and img.detail then part.detail = img.detail end
            parts[#parts + 1] = part
          end
        end
        if #parts > 0 then
          out[#out + 1] = { type = "message", role = "user", content = parts }
        end
      end
    end
  end
  return out
end

local function wire_tools(tools)
  local out = {}
  for _, def in ipairs(type(tools) == "table" and tools or {}) do
    local fn = def["function"] or def
    if type(fn.name) ~= "string" or fn.name == "" then
      error("openai-responses: 工具有一项没有 name", 0)
    end
    out[#out + 1] = {
      type = "function",
      name = fn.name,
      description = fn.description,
      parameters = fn.parameters or fn.schema or { type = "object", properties = {} },
      strict = fn.strict,
    }
  end
  if #out == 0 then return nil end
  return out
end

-- 一帧事件 → 内部事件。返回 false 表示停止读流。
local function handle(st, event)
  local kind = type(event.type) == "string" and event.type or ""
  if kind == "response.output_text.delta" then
    return add_text(st, "text", event.delta)
  elseif kind == "response.reasoning_summary_text.delta" or kind == "response.reasoning_text.delta" then
    return add_text(st, "thinking", event.delta)
  elseif kind == "response.output_item.added" then
    local item = type(event.item) == "table" and event.item or {}
    if item.type == "function_call" then
      -- 头：call_id 与 name 在这里，参数靠后面 delta 拼。
      local index = type(event.output_index) == "number" and event.output_index or 0
      st.toolcalls.push(st.acc, {
        index = index,
        id = item.call_id or item.id,
        ["function"] = { name = item.name, arguments = "" },
      })
      st.items[item.id or item.call_id] = index
    end
    return true
  elseif kind == "response.function_call_arguments.delta" then
    local index = type(event.output_index) == "number" and event.output_index
      or st.items[event.item_id] or 0
    st.toolcalls.push(st.acc, { index = index, ["function"] = { arguments = event.delta } })
    return true
  elseif kind == "response.output_item.done" then
    local item = type(event.item) == "table" and event.item or {}
    if item.type == "function_call" then
      -- 尾巴：有的网关不发 delta，只在 done 里给整串 arguments。
      if type(item.arguments) == "string" and item.arguments ~= "" then
        local index = type(event.output_index) == "number" and event.output_index or 0
        local have = st.items[item.id or item.call_id]
        if have == nil or st.acc._tc == nil then
          st.toolcalls.push(st.acc, {
            index = index, id = item.call_id or item.id,
            ["function"] = { name = item.name, arguments = item.arguments },
          })
          st.items[item.id or item.call_id] = index
        end
      end
    end
    return true
  elseif kind == "response.completed" or kind == "response.incomplete" then
    local response = type(event.response) == "table" and event.response or {}
    local usage = type(response.usage) == "table" and response.usage or nil
    if usage then
      local ev = { kind = "usage" }
      local input, output = usage.input_tokens, usage.output_tokens
      if type(input) == "number" then ev.input = input end
      if type(output) == "number" then ev.output = output end
      local details = type(usage.input_tokens_details) == "table" and usage.input_tokens_details or {}
      if type(details.cached_tokens) == "number" then ev.cached = details.cached_tokens end
      local odetails = type(usage.output_tokens_details) == "table" and usage.output_tokens_details or {}
      if type(odetails.reasoning_tokens) == "number" then ev.reasoning = odetails.reasoning_tokens end
      if next(ev, "kind") and not emit(st, ev) then return false end
    end
    local reason = kind == "response.incomplete" and "incomplete" or "stop"
    return finish(st, reason)
  elseif kind == "response.failed" or kind == "error" then
    local response = type(event.response) == "table" and event.response or {}
    local err = type(response.error) == "table" and response.error.message or event.message
    st.failure = tostring(err or "提供商在流里报了一个错")
    return false
  end
  -- response.created / in_progress / content_part.* / *.done 等不进内部事件。
  return true
end

local function finish(st, reason)
  if st.stopped then return true end
  st.stopped = true
  st.reason = st.reason or reason
  st.calls = st.toolcalls.finish(st.acc)
  for i, call in ipairs(st.calls) do
    emit(st, { kind = "tool_call", index = i - 1, id = call.id, name = call.name,
      arguments = call.arguments })
  end
  return emit(st, { kind = "stop", reason = st.reason })
end

--- 发起一次流式请求。
--- -> { status, text, thinking, tool_calls, usage, stop } | nil, 原因
function M.stream(opts)
  if type(opts) ~= "table" or type(opts.on_event) ~= "function"
    or type(opts.model) ~= "string" or opts.model == "" then
    error("openai-responses: 需要 {model, on_event}", 2)
  end
  local st = { opts = opts, toolcalls = dep(opts, "toolcalls"), acc = {}, text = {},
    thinking = {}, items = {} }

  local system_parts = {}
  local input = wire_input(opts.messages, system_parts)
  -- system 走顶层 instructions（官方推荐的形状）；也接受 system 消息里的内容。
  local instructions = nil
  do
    local chunks = {}
    for _, part in ipairs(system_parts) do
      if type(part.text) == "string" and part.text ~= "" then chunks[#chunks + 1] = part.text end
    end
    if type(opts.system) == "string" and opts.system ~= "" then
      table.insert(chunks, 1, opts.system)
    elseif type(opts.system) == "table" then
      for _, msg in ipairs(opts.system) do
        local text = type(msg) == "table" and msg.content
        if type(text) == "string" and text ~= "" then table.insert(chunks, 1, text) end
      end
    end
    if #chunks > 0 then instructions = table.concat(chunks, "\n\n") end
  end

  local body = {
    model = opts.model,
    stream = true,
    input = input,
    store = false,
    parallel_tool_calls = true,
  }
  if instructions then body.instructions = instructions end
  local tools = wire_tools(opts.tools)
  if tools then
    body.tools = tools
    body.tool_choice = "auto"
  end
  local effort = opts.reasoning_effort
  if type(effort) == "string" and effort ~= "" then
    body.reasoning = { effort = effort }
  end
  -- Responses API 的输出上限字段名是 max_output_tokens（Chat Completions 是 max_tokens）。
  local max_tokens = tonumber(opts.max_tokens)
  if max_tokens and max_tokens > 0 then
    body.max_output_tokens = math.floor(max_tokens)
  end

  local net = type(opts.deps) == "table" and opts.deps.net or host.net
  if type(net) ~= "table" or type(net.stream) ~= "function" then
    error("openai-responses: 这个宿主没有 host.net.stream", 2)
  end
  local result, err = net.stream({
    url = endpoint(opts.base_url),
    method = "POST",
    headers = headers(opts.key),
    body = host.json_encode(body),
    timeout = opts.timeout,
    idle_timeout = opts.idle_timeout,
    proxy = opts.proxy,
    on_event = function(frame)
      if st.stopped then return false end
      local data = type(frame.data) == "string" and frame.data:match("^%s*(.-)%s*$") or ""
      if data == "" or data == "[DONE]" then return true end
      local parsed, why = host.json_decode(data)
      if type(parsed) ~= "table" then
        st.failure = ("openai-responses: 这一帧解不成 JSON（%s）：%s")
          :format(tostring(why), data:sub(1, 200))
        return false
      end
      local keep = handle(st, parsed)
      if st.stopped then return false end
      return keep and true or false
    end,
  })
  if result == nil then
    local got = table.concat(st.text)
    if got == "" then return nil, "openai-responses: " .. tostring(err) end
    st.reason = st.reason or "truncated"
    finish(st, st.reason)
    return { status = 200, text = got, thinking = table.concat(st.thinking),
      tool_calls = st.calls or {}, usage = st.usage, stop = st.reason }
  end
  if st.failure then return nil, st.failure end
  finish(st, st.reason)
  return {
    status = type(result) == "table" and result.status or result,
    text = table.concat(st.text),
    thinking = table.concat(st.thinking),
    tool_calls = st.calls or {},
    usage = st.usage,
    stop = st.reason,
  }
end

setmetatable(M, { __call = function(_, opts) return M.stream(opts) end })

return M
