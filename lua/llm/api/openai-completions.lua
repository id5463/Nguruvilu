-- OpenAI Chat Completions：拼请求体、发 SSE、翻成内部事件。
--
-- 只做传输和翻译。消息怎么攒、工具怎么跑、预算怎么算都在上面那层，所以本文件
-- 不读 state，也不留跨请求的状态。

local M = {}

-- 不写这个，OpenAI 系网关整个流里一个 usage 都不报，成本就永远是 0；多出来的
-- 字段各家网关都忽略。
local STREAM_OPTIONS = { include_usage = true }

-- 兄弟模块从参数拿。装配点先加载它们，包换掉之后 package.loaded 里已经是新的；
-- require 会把这个文件绑死在旧的那一份上，这正是"不许 require 兄弟模块"要防的。
local function dep(opts, name)
  local deps = type(opts.deps) == "table" and opts.deps or nil
  local module = deps and deps[name]
  if module ~= nil then
    return module
  end
  module = package.loaded["llm." .. name]
  if module == nil then
    error(("openai-completions: 缺 llm.%s，请从 opts.deps.%s 传进来"):format(name, name), 0)
  end
  return module
end

-- 有的网关（Azure）配的就是完整路径，再拼一次是 404。
local function endpoint(base)
  if type(base) ~= "string" or base == "" then
    error("openai-completions: 缺 base_url", 0)
  end
  local trimmed = (base:gsub("/+$", ""))
  if trimmed:find("/chat/completions$") then
    return trimmed
  end
  return trimmed .. "/chat/completions"
end

-- 空 key 是本地端点（llama.cpp、Ollama）的常态，发一个空的 `Bearer ` 会被判 401。
local function headers(key)
  local fields = {
    ["Content-Type"] = "application/json",
    Accept = "text/event-stream",
  }
  if type(key) == "string" and key ~= "" then
    fields.Authorization = "Bearer " .. key
  end
  -- 契约 3.2 写的是 map，host/net/mod.rs 现在按 {{name, value}} 序列读；两种都放，
  -- 免得一侧改了编码就静默丢掉鉴权头。
  local out = {}
  for name, value in pairs(fields) do
    out[#out + 1] = { name, value }
    out[name] = value
  end
  return out
end

-- 调用方什么都不返回是常态（只负责打印），所以只有显式 `false` 或 `nil, "stop"`
-- 才算"停"；把裸 nil 当停会让第一段正文之后什么都不再来。
--
-- 说了停之后一个事件都不再发：用户点的是停止，再补一个收尾事件等于让上面那层
-- 在已经收起来的界面上继续画。
local function emit(st, event)
  if st.mute then
    return false
  end
  local keep, why = st.opts.on_event(event)
  if keep == false or (keep == nil and why == "stop") then
    st.mute = true
    return false
  end
  return true
end

local function flush(st)
  if st.calls ~= nil then
    return st.calls
  end
  st.calls = st.toolcalls.finish(st.acc)
  for i, call in ipairs(st.calls) do
    emit(st, {
      kind = "tool_call",
      index = i - 1,
      id = call.id,
      name = call.name,
      arguments = call.arguments,
    })
  end
  return st.calls
end

local function finish(st, reason)
  -- 一次响应会来两个 stop（`finish_reason` 一个、`[DONE]` 一个）；再发一遍会让
  -- 上面那层的收尾逻辑跑两次。
  if st.stopped then
    return true
  end
  st.stopped = true
  st.reason = reason
  flush(st)
  return emit(st, { kind = "stop", reason = reason })
end

local function handle(st, event)
  local kind = event.kind
  if kind == "tool_call" then
    st.toolcalls.push(st.acc, event.delta)
    return true
  end
  if kind == "text" then
    st.text[#st.text + 1] = event.delta
  elseif kind == "thinking" then
    st.thinking[#st.thinking + 1] = event.delta
  elseif kind == "usage" then
    st.usage = event
  elseif kind == "stop" then
    return finish(st, event.reason)
  end
  return emit(st, event)
end

local function on_frame(st)
  return function(frame)
    -- 已经收到 stop 的帧不该再往下读：Rust 那个流对每一帧都一样处理，不
    -- 知道"这条响应已经说完了"，于是它会继续等在 socket 上，一直到空闲超时
    -- 才放手 —— 一个两秒就能答完的问题花掉了 45 秒，全耗在这里。
    --
    -- 返回 `false` 是那边唯一认的停信号（`nil, "stop"` 是 Lua 内部约定，
    -- 传到 Rust 就只剩"继续"）。
    if st.stopped then
      return false
    end
    local events, err = st.sse.all(frame)
    if events == nil then
      st.failure = err
      return false
    end
    for _, event in ipairs(events) do
      if not handle(st, event) then
        return false
      end
    end
    -- `handle` 里收到 stop 也会走到这儿：那说明这一帧就是最后一帧。
    return not st.stopped
  end

end

local function summary(st, result)
  -- host.net.stream returns the status code as a plain number; a table here
  -- would mean the shape changed under us, so take either without crashing.
  local status = type(result) == "table" and result.status or result
  return {
    status = status,
    text = table.concat(st.text),
    thinking = table.concat(st.thinking),
    tool_calls = st.calls or {},
    usage = st.usage,
    stop = st.reason,
  }
end

--- 发起一次流式请求，边收边把事件交给 `opts.on_event`。
---
--- -> { status, text, thinking, tool_calls, usage, stop } | nil, 原因
function M.stream(opts)
  if type(opts) ~= "table" then
    error("openai-completions: 参数必须是表", 2)
  end
  if type(opts.on_event) ~= "function" then
    error("openai-completions: 缺 on_event", 2)
  end
  if type(opts.model) ~= "string" or opts.model == "" then
    error("openai-completions: 缺 model", 2)
  end

  local wire = dep(opts, "wire")
  local st = {
    opts = opts,
    sse = dep(opts, "sse"),
    toolcalls = dep(opts, "toolcalls"),
    acc = {},
    text = {},
    thinking = {},
  }
  local body = wire.build({
    model = opts.model,
    messages = opts.messages,
    system = opts.system,
    tools = opts.tools,
    stream = true,
    max_tokens = opts.max_tokens,
    reasoning_effort = opts.reasoning_effort,
    extra_body = opts.extra_body,
  })
  body.stream_options = STREAM_OPTIONS

  local net = (type(opts.deps) == "table" and opts.deps.net) or host.net
  if type(net) ~= "table" or type(net.stream) ~= "function" then
    error("openai-completions: 这个宿主没有 host.net.stream", 2)
  end
  local result, err = net.stream({
    url = endpoint(opts.base_url),
    method = "POST",
    headers = headers(opts.key),
    body = host.json_encode(body),
    timeout = opts.timeout,
    idle_timeout = opts.idle_timeout,
    proxy = opts.proxy,
    on_event = on_frame(st),
  })
  if result == nil then
    -- 网关会间歇性地掐断流：Node 的 fetch 在同一批请求上也是 ECONNRESET，
    -- 实测约三分之一的请求收不到 `finish_reason` 连接就没了。
    --
    -- 这时已经收到的正文就是答案。把它丢掉、报一句 "stream stalled"，等于
    -- 让三分之一的问题白跑，而那些问题在网关那边其实已经答完了。所以有内容
    -- 就照内容收尾，只有一片空白才算真的失败。
    local got = table.concat(st.text)
    if got == "" then
      return nil, ("openai-completions: %s"):format(tostring(err))
    end
    st.reason = st.reason or "truncated"
    finish(st, st.reason)
    return summary(st, 200)
  end
  if st.failure then
    return nil, st.failure
  end
  -- 有的服务器不发 `[DONE]` 就断连接，补一个 stop，否则上面那层永远等不到结束。
  finish(st, st.reason)
  return summary(st, result)
end

setmetatable(M, {
  __call = function(_, opts)
    return M.stream(opts)
  end,
})

return M
