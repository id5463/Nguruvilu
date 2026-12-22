-- Google Gemini（generateContent 原生协议）：拼请求体、发 SSE、翻成内部事件。
--
-- # 为什么要单独一份
--
-- 御三家（OpenAI / Anthropic / Google）的请求体各不相同。OpenAI 兼容网关能接
-- Gemini 的兼容端点（`.../v1beta/openai`），但那是 Google 的翻译层：字段名、
-- 工具声明（Gemini 是 functionDeclarations，参数 schema 只认 OpenAPI 子集）、
-- 思考块（`part.thought=true`）都不是 Chat Completions 的样子。
--
-- 原生协议走 `models/{model}:streamGenerateContent?alt=sse`，鉴权用
-- `x-goog-api-key`（不是 Bearer）。

local M = {}

local BASE = "https://generativelanguage.googleapis.com/v1beta"
local NO_ARGS = { type = "object", properties = {} }
-- Gemini 的 `finishReason` → 内部词汇（与 Anthropic / OpenAI 那条路同一套）。
--
-- 关键一条：`MAX_TOKENS` 不转成 `length`，loop.lua 的"输出预算被思考吃光"判定
-- （`turn.stop == "length"`）在 Google 这条路上永远不成立，只会给用户发一条
-- 空白答案；`SAFETY` / `RECITATION` 转成 `content_filter`，和 OpenAI 的
-- `content_filter` 对齐，上层按同一个词判断"被内容策略掐了"。
local STOP_REASONS = {
  STOP = "stop", MAX_TOKENS = "length", SAFETY = "content_filter",
  RECITATION = "content_filter", PROHIBITED_CONTENT = "content_filter",
  BLOCKLIST = "content_filter", SPII = "content_filter",
  MALFORMED_FUNCTION_CALL = "malformed_tool_call", IMAGE_SAFETY = "content_filter",
  OTHER = "stop",
}

-- 不认识的收尾原因原样留着：上层拿它打日志（`stop=…`），比吞掉的 nil 有用。
local function map_stop(reason)
  if type(reason) ~= "string" or reason == "" then return nil end
  return STOP_REASONS[reason] or reason
end

-- 兄弟模块从参数拿（require 会把本文件钉死在装配那一刻的那份上）。
local function dep(opts, name)
  local deps = type(opts.deps) == "table" and opts.deps or nil
  local module = deps and deps[name]
  if module ~= nil then return module end
  module = package.loaded["llm." .. name]
  if module == nil then
    error(("google-generative: 缺 llm.%s，请从 opts.deps.%s 传进来"):format(name, name), 0)
  end
  return module
end

-- 计数可能是数字，也可能是网关重新编码的字符串；非整数不算。
local function count_of(value)
  if type(value) == "string" then value = tonumber(value:match("^%s*(.-)%s*$")) end
  if type(value) == "number" and value >= 0 and value == math.floor(value) then return value end
end

local function headers(key)
  local out = {
    { "content-type", "application/json" },
    { "accept", "text/event-stream" },
  }
  if type(key) == "string" and key ~= "" then
    -- Gemini 的原生鉴权头是 x-goog-api-key（不认 Authorization: Bearer）。
    out[#out + 1] = { "x-goog-api-key", key }
  end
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

-- 内部消息（OpenAI 形状）→ Gemini 的 contents。
--
-- 硬差异：
--   · system 是顶层 systemInstruction（不是 messages 里的一条）
--   · 角色只有 user / model（没有 assistant / tool）
--   · 工具调用是 model 的 {functionCall={name,args}} 部分
--   · 工具结果是 user 的 {functionResponse={name,response}} 部分
--   · 图片是 {inlineData={mimeType,data}}（data URL 拆出来）
local function parts_of(msg)
  local out = {}
  local function add(text)
    if type(text) == "string" and text ~= "" then out[#out + 1] = { text = text } end
  end
  if type(msg.content) == "string" then
    add(msg.content)
  elseif type(msg.content) == "table" then
    for _, block in ipairs(msg.content) do
      if type(block) == "table" and type(block.text) == "string" then add(block.text) end
    end
  end
  return out
end

local function data_url(url)
  local media, data = tostring(url):match("^data:([^;]+);base64,(.*)$")
  if not media then return nil end
  return { inlineData = { mimeType = media, data = data } }
end

local function wire_messages(list, system_parts)
  local contents = {}
  for _, msg in ipairs(type(list) == "table" and list or {}) do
    if type(msg) == "table" and msg.role ~= nil then
      if msg.role == "system" then
        for _, part in ipairs(parts_of(msg)) do system_parts[#system_parts + 1] = part end
      elseif msg.role == "tool" then
        -- 工具结果：user 的 functionResponse（response 必须是对象）。
        local payload = msg.content
        if type(payload) ~= "table" then payload = { result = tostring(payload or "") } end
        contents[#contents + 1] = { role = "user", parts = {
          { functionResponse = { name = msg.name or "tool", response = payload } },
        } }
      else
        local parts = parts_of(msg)
        if msg.role == "assistant" then
          for _, call in ipairs(type(msg.tool_calls) == "table" and msg.tool_calls or {}) do
            -- pcall：坏 arguments 是模型自己产出的串，历史上攒下来的偶尔解不开
            -- （截断 / 老拼接 bug）。没有 pcall 时 host.json_decode 会抛，请求
            -- 发不出去还看不出是哪一条；这里要报的是这条调用的错。
            local ok, args, why = pcall(host.json_decode, call.arguments or "{}")
            if not ok then args, why = nil, args end
            if type(args) ~= "table" then
              error(("google-generative: %s 的 arguments 不是 JSON 对象（%s）")
                :format(tostring(call.name), tostring(why):match("^[^\n]*") or ""), 0)
            end
            parts[#parts + 1] = { functionCall = { name = call.name, args = args } }
          end
        else
          for _, img in ipairs(type(msg.images) == "table" and msg.images or {}) do
            local url = type(img) == "string" and img or (type(img) == "table" and img.url)
            local part = url and data_url(url)
            if part then parts[#parts + 1] = part end
          end
        end
        -- Gemini 拒绝空 parts（400）。
        if #parts > 0 then
          contents[#contents + 1] = { role = msg.role == "assistant" and "model" or "user", parts = parts }
        end
      end
    end
  end
  return contents
end

local function wire_tools(tools)
  local out = {}
  for _, def in ipairs(type(tools) == "table" and tools or {}) do
    local fn = def["function"] or def
    if type(fn.name) ~= "string" or fn.name == "" then
      error("google-generative: 工具有一项没有 name", 0)
    end
    out[#out + 1] = {
      name = fn.name,
      description = fn.description,
      parameters = fn.parameters or fn.schema or NO_ARGS,
    }
  end
  if #out == 0 then return nil end
  return { { functionDeclarations = out } }
end

-- Gemini 的 `usageMetadata` 是**每帧重发的累计快照**（不是增量），而上层
-- （`agent.loop` 的 add_usage）把收到的每条 usage 事件**相加**。原样每帧发一遍，
-- 输入 token 就被记成"帧数 × 真实值"（实测三帧：input 30/30/30 → 记成 90，
-- output 1/8/20 → 记成 29，而真实是 30/20）—— 成本、压缩阈值、measured 窗口
-- 全跟着虚高。这里和 Anthropic 那条路用同一个办法：只发比上一次多的那一截。
local function usage_of(st, meta)
  if type(meta) ~= "table" then return nil end
  local input = count_of(meta.promptTokenCount)
  local output = count_of(meta.candidatesTokenCount)
  local cached = count_of(meta.cachedContentTokenCount)
  local thoughts = count_of(meta.thoughtsTokenCount)
  -- 有的网关（OpenAI 兼容翻译层、Vertex 的某些端点）把思考 token 算进
  -- `candidatesTokenCount` 里，有的又单列：同一个数字两种口径。`totalTokenCount`
  -- 是判别式——它要么等于 prompt+candidates，要么等于 prompt+candidates+thoughts。
  -- 前一种再单报 thinking 就是重复计费（实测：total 30 = prompt10+cand20，
  -- thoughts 8 已在 20 里面，再报出去上层一加就成了 28）。
  if thoughts and output and input then
    local total = count_of(meta.totalTokenCount)
    if total and total == input + output and total ~= input + output + thoughts then
      thoughts = nil
    end
  end
  local snapshot = { input = input, output = output, cached = cached, reasoning = thoughts }
  local event
  for key, value in pairs(snapshot) do
    if value then
      st.usage[key] = math.max(st.usage[key] or 0, value)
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

local function finish(st, reason)
  if st.stopped then return true end
  st.stopped = true
  st.reason = reason or st.reason
  st.calls = st.toolcalls.finish(st.acc)
  for i, call in ipairs(st.calls) do
    emit(st, { kind = "tool_call", index = i - 1, id = call.id, name = call.name,
      arguments = call.arguments })
  end
  return emit(st, { kind = "stop", reason = st.reason })
end

-- 一帧：`{"candidates":[{"content":{"parts":[...],"role":"model"},"finishReason":"STOP"}],"usageMetadata":{...}}`
local function handle(st, text)
  -- pcall：坏 JSON 时 host.json_decode 是抛而不是返回 nil（同 sse.lua 那条）。
  local ok, parsed, why = pcall(host.json_decode, text)
  if not ok then parsed, why = nil, parsed end
  if type(parsed) ~= "table" then
    -- 宿主抛的错带整段栈回溯：只留第一行（哪一行第几列），否则一条帧错误
    -- 会变成十几行栈。
    st.failure = ("google-generative: 这一帧解不成 JSON（%s）：%s")
      :format(tostring(why):match("^[^\n]*") or "", tostring(text):sub(1, 200))
    return false
  end
  if parsed.error then
    local message = type(parsed.error) == "table" and parsed.error.message or parsed.error
    st.failure = tostring(message or "提供商在流里报了一个错")
    return false
  end
  local usage = usage_of(st, parsed.usageMetadata)
  if usage and not emit(st, usage) then return false end
  local candidates = type(parsed.candidates) == "table" and parsed.candidates or {}
  for _, candidate in ipairs(candidates) do
    local content = type(candidate.content) == "table" and candidate.content or {}
    for _, part in ipairs(type(content.parts) == "table" and content.parts or {}) do
      if type(part.text) == "string" and part.text ~= "" then
        -- thought=true 是思考块，和正文分开记。
        local kind = part.thought and "thinking" or "text"
        local buf = kind == "text" and st.text or st.thinking
        buf[#buf + 1] = part.text
        if not emit(st, { kind = kind, delta = part.text }) then return false end
      end
      if type(part.functionCall) == "table" then
        local call = part.functionCall
        st.toolcalls.push(st.acc, {
          index = st.call_index,
          id = call.id or ("call_" .. tostring(st.call_index + 1)),
          ["function"] = { name = call.name, arguments = host.json_encode(call.args or {}) },
        })
        st.call_index = st.call_index + 1
      end
    end
    if type(candidate.finishReason) == "string" and candidate.finishReason ~= ""
      and candidate.finishReason ~= "FINISH_REASON_UNSPECIFIED" then
      -- 转成内部词汇（STOP→stop / MAX_TOKENS→length / SAFETY→content_filter）。
      -- 只取第一条候选的理由：多候选时后写的会盖掉第一条，而流式只渲染第一条。
      if st.reason == nil then st.reason = map_stop(candidate.finishReason) end
    end
  end
  if st.reason ~= nil then return finish(st, st.reason) end
  return true
end

--- 发起一次流式请求。
--- -> { status, text, thinking, tool_calls, usage, stop } | nil, 原因
function M.stream(opts)
  if type(opts) ~= "table" or type(opts.on_event) ~= "function"
    or type(opts.model) ~= "string" or opts.model == "" then
    error("google-generative: 需要 {model, on_event}", 2)
  end
  -- usage / sent 两张表：`usage` 记到目前见过的最大值（返回值要它），`sent` 记
  -- 已经报给上层多少，差出来的那一截才是这一帧该发的事件（见 usage_of）。
  local st = { opts = opts, toolcalls = dep(opts, "toolcalls"), acc = {}, text = {},
    thinking = {}, call_index = 0, usage = {}, sent = {} }

  local system_parts = {}
  local body = {
    contents = wire_messages(opts.messages, system_parts),
    generationConfig = {},
  }
  if opts.system ~= nil then
    local sys = opts.system
    if type(sys) == "string" then
      if sys ~= "" then system_parts[#system_parts + 1] = { text = sys } end
    elseif type(sys) == "table" then
      for _, msg in ipairs(sys) do
        for _, part in ipairs(parts_of(msg)) do system_parts[#system_parts + 1] = part end
      end
    end
  end
  if #system_parts > 0 then body.systemInstruction = { parts = system_parts } end
  local tools = wire_tools(opts.tools)
  if tools then body.tools = tools end
  local max_tokens = tonumber(opts.max_tokens)
  if max_tokens and max_tokens > 0 then body.generationConfig.maxOutputTokens = math.floor(max_tokens) end

  local base = ((type(opts.base_url) == "string" and opts.base_url ~= "") and opts.base_url or BASE)
    :gsub("/+$", "")
  local net = type(opts.deps) == "table" and opts.deps.net or host.net
  if type(net) ~= "table" or type(net.stream) ~= "function" then
    error("google-generative: 这个宿主没有 host.net.stream", 2)
  end
  local url = base .. "/models/" .. opts.model .. ":streamGenerateContent?alt=sse"
  local result, err = net.stream({
    url = url,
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
      local keep = handle(st, data)
      if st.stopped then return false end
      return keep and true or false
    end,
  })
  if result == nil then
    local got = table.concat(st.text)
    if got == "" then return nil, "google-generative: " .. tostring(err) end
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
