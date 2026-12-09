-- 一次请求：发出去，把流收干净，交出一份能写进历史的结果。
--
-- 循环只关心"还问不问"和"停没停"，历史和工具都在它那边。本文件不碰 session、
-- 不读状态树、不认识 settings，所以包可以整只换掉它，测试也能单独跑它。

local M = {}

-- 只留三个字段：调用方拿到本条就是为了配一条 tool_result，别的都是流里的内部记账。
local function call_of(call)
  local arguments = call.arguments
  if arguments == nil then arguments = "{}" end
  return { id = call.id, name = call.name, arguments = arguments }
end

-- 两个 api 实现都发累计快照（OpenAI 只发一帧，Anthropic 每帧发全量），所以逐键取
-- 最大值而不是相加：相加会把同一份 input_tokens 记两次，成本正好翻倍。
local function merge_usage(total, usage)
  for key, value in pairs(usage) do
    local old = total[key]
    if type(value) == "number" and (old == nil or value > old) then
      total[key] = value
    end
  end
end

-- 事件的形状来自各家网关，这里逐帧筛而不是收尾时再猜：漏掉的正文比错位的一帧好查。
local function record(st, event)
  local kind = type(event) == "table" and event.kind or nil
  if kind == "text" then
    if type(event.delta) == "string" and event.delta ~= "" then
      st.parts[#st.parts + 1] = event.delta
    end
  elseif kind == "tool_call" then
    st.calls[#st.calls + 1] = call_of(event)
  elseif kind == "usage" then
    merge_usage(st.usage, event)
  elseif kind == "stop" then
    if type(event.reason) == "string" and event.reason ~= "" then
      st.finish_reason = event.reason
    end
  end
end

-- 观察者在场时，它的返回值要原样回到 api 层：`nil, "stop"` 是契约 3.2 的中止信号，
-- 在这里吞掉就等于把"用户点了停止"变成一个还在继续的流。
local function observer(st)
  local on_event = st.on_event
  return function(event)
    -- 说过停之后到的帧一律不进结果：宿主通常已经断开，但 api 层若还在喂，
    -- 那半句就会被当成答案的一部分写进历史。
    if st.muted then return nil, "stop" end
    local keep, why
    if on_event ~= nil then keep, why = on_event(event) end
    if keep == false or (keep == nil and why == "stop") then
      st.muted = true
      return keep, why
    end
    record(st, event)
    if keep == nil then return true end
    return keep
  end
end

-- 契约 5.5 是 `llm.stream(request, on_event)`，而 api 实现读的是 `request.on_event`；
-- 两条路都接，缺一条就是正文收到了、没人看见。
local function send(client, request, on_event)
  if type(client) == "function" then
    return client(request, on_event)
  end
  if type(client) == "table" then
    if type(client.stream) == "function" then
      return client.stream(request, on_event)
    end
    local mt = getmetatable(client)
    if type(mt) == "table" and type(mt.__call) == "function" then
      return client(request, on_event)
    end
  end
  error(("agent.step: client 没有 stream，也不是可调用的表或函数（收到 %s）"):format(type(client)), 0)
end

local function assemble(st, summary)
  local text = table.concat(st.parts)
  -- 流里一段正文都没有时才用收尾那份：两处都有时拼起来会让同一句话说两遍。
  if #st.parts == 0 and type(summary.text) == "string" then text = summary.text end

  local calls = st.calls
  if #calls == 0 and type(summary.tool_calls) == "table" then
    calls = {}
    for _, call in ipairs(summary.tool_calls) do
      calls[#calls + 1] = call_of(call)
    end
  end

  -- 流里报过用量就用流里那片；收尾那份只在流里一个都没有时兜底，否则成本翻倍。
  local usage = st.usage
  if next(usage) == nil and type(summary.usage) == "table" then
    merge_usage(usage, summary.usage)
  end

  local finish = st.finish_reason
  if finish == nil and type(summary.stop) == "string" and summary.stop ~= "" then
    finish = summary.stop
  end
  return { text = text, tool_calls = calls, usage = usage, finish_reason = finish }
end

--- 发一次请求并收完事件。-> { text, tool_calls, usage, finish_reason } | nil, 原因
---
--- `request` 本身不改：调用方可能把它留着重放（重试、日志），往里塞 `on_event`
--- 会让重放时出现第二个观察者。
function M.step(opts)
  if type(opts) ~= "table" then
    error("agent.step: 参数必须是 { client, request, on_event }", 2)
  end
  local client, request, on_event = opts.client, opts.request, opts.on_event
  if type(request) ~= "table" then
    error(("agent.step: request 必须是表（模型、消息、工具都在里面），收到 %s")
      :format(type(request)), 2)
  end
  if on_event ~= nil and type(on_event) ~= "function" then
    error(("agent.step: on_event 必须是函数或 nil，收到 %s"):format(type(on_event)), 2)
  end

  local st = { parts = {}, calls = {}, usage = {}, on_event = on_event }
  local see = observer(st)
  local payload = {}
  for key, value in pairs(request) do payload[key] = value end
  payload.on_event = see

  local summary, err = send(client, payload, see)
  if summary == nil then
    -- 被叫停时 api 层通常也给不出收尾表（流是断的），半截答案不写进历史，留给上层判停。
    return nil, err or "llm 没返回结果，也没说原因"
  end
  if type(summary) ~= "table" then
    return nil, ("agent.step: llm 返回了 %s，不是收尾表"):format(type(summary))
  end
  return assemble(st, summary)
end

setmetatable(M, {
  __call = function(_, opts)
    return M.step(opts)
  end,
})

return M
