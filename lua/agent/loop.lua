-- 一轮对话的循环本体：请求、事件、工具、再请求，直到模型不再要工具。
-- 没有 max_steps（契约 §5.7）：预算属于包。停只有 cancel 和 mission 挂起两个来源。

local M = {}

local function dep(opts, name, required)
  local module = (type(opts.deps) == "table" and opts.deps[name]) or package.loaded[name]
  if module == nil and required then
    error(("agent.loop: 缺 %s，请从 opts.deps.%s 传进来"):format(name, name), 0)
  end
  return module
end

-- settings 可能是 effective() 的表、settings 模块本身或一个查询函数；哪种由装配点决定。
local function getter(settings)
  if type(settings) == "function" then return settings end
  if type(settings) == "table" and type(settings.read) == "function" then return settings.read end
  return function(key) return type(settings) == "table" and settings[key] or nil end
end

local now = host.now or function() return os.time() * 1000 end

-- mission 的真相在状态树里，循环不持有它。
local function stopping(opts)
  local cancel = opts.cancel
  if (type(cancel) == "function" and cancel()) or (type(cancel) == "table" and cancel.cancelled) then
    return "cancel"
  end
  local state = opts.mission == nil and dep(opts, "state")
  local mission = opts.mission or (state and state.read("mission"))
  if type(mission) == "table" and mission.suspended then return "mission" end
end

local function emit(opts, event)
  if not opts.on_event then return end
  event.session = event.session or opts.session.id
  -- 包可以在事件出口上看一眼：`dispatch` 上有一条 `event` 就走它的返回值。
  -- 返回 nil 表示"这条我不要了"，返回表表示"改成这条发出去"。这一层是只读的
  -- 放大器，不是第二个事件源（契约 §4.2：内核产生、别人只消费）。
  local dispatch = package.loaded["dispatch"]
  if type(dispatch) == "table" and type(dispatch.has) == "function"
    and dispatch.has("event") and type(dispatch.call) == "function" then
    local ok, replaced = pcall(dispatch.call, "event", { event = event })
    if ok then
      if replaced == nil then return end
      if type(replaced) == "table" then event = replaced end
    end
  end
  opts.on_event(event)
end

local function add_usage(total, event)
  for key, value in pairs(event) do
    if type(value) == "number" then total[key] = (total[key] or 0) + value end
  end
end

local function arguments_of(call)
  local raw = call.arguments
  if type(raw) ~= "string" or raw == "" then
    return type(raw) == "table" and raw or {}
  end
  local args = host.json_decode(raw)
  if type(args) ~= "table" then return nil, ("参数不是 JSON 对象：%s"):format(raw) end
  return args
end

local function request_step(opts, schemas)
  local turn = { parts = {}, calls = {}, usage = {} }
  local function on_event(event)
    -- 先看停再看内容：按下停止之后到的那一帧不该再进历史。
    if stopping(opts) then return nil, "stop" end
    local kind = event.kind
    if kind == "text" then
      turn.parts[#turn.parts + 1] = event.delta
      emit(opts, { ev = "text", delta = event.delta })
    elseif kind == "thinking" then
      emit(opts, { ev = "thinking", delta = event.delta })
    elseif kind == "tool_call" then
      turn.calls[#turn.calls + 1] = event
    elseif kind == "usage" then
      add_usage(turn.usage, event)
    end
    return true
  end

  local get = opts.get
  -- 设置先于 session.model：model 是立刻生效的键（settings 的 IMMEDIATE）。
  local request = {
    model = opts.model or get("model") or opts.session.model,
    messages = opts.session.messages, system = opts.system_text, tools = schemas,
    base_url = get("base_url"), key = get("api_key"), max_tokens = get("max_output_tokens"),
    timeout = get("llm_timeout_secs"), idle_timeout = get("stream_idle_secs"),
    proxy = get("proxy"),
    on_event = on_event,
  }
  if type(request.model) ~= "string" or request.model == "" then
    error("agent.loop: 不知道用哪个模型（settings.model 和 session.model 都没有）", 0)
  end

  -- 包可以在请求出去之前改它（换 api、塞 extra_body、改 base_url）：返回表就按
  -- 表覆盖，返回 nil 就照原样发。整段接管一次请求不在这里 —— 那是"换掉
  -- `agent.loop` 本身"的事，用 `package.loaded` 换模块比在这里留一个大口子清楚。
  local dispatch = package.loaded["dispatch"]
  if type(dispatch) == "table" and type(dispatch.has) == "function"
    and dispatch.has("llm.request") and type(dispatch.call) == "function" then
    local ok, changed = pcall(dispatch.call, "llm.request", { request = request })
    if not ok then
      return nil, ("agent.loop: llm.request 钩子抛错：%s"):format(tostring(changed))
    end
    if type(changed) == "table" then
      for key, value in pairs(changed) do request[key] = value end
    end
  end

  -- 包可以在请求出去之前改它（换 api、塞 extra_body、改 base_url）。返回表就按
  -- 表覆盖，返回 nil 就照原样发。整段接管一次请求不在这里 —— 那是"换掉
  -- `agent.loop` 本身"的事，用 `package.loaded` 换模块比在这里留一个大口子清楚。
  local dispatch = package.loaded["dispatch"]
  if type(dispatch) == "table" and type(dispatch.has) == "function"
    and dispatch.has("llm.request") and type(dispatch.call) == "function" then
    local ok, changed = pcall(dispatch.call, "llm.request", { request = request })
    if not ok then
      return nil, ("agent.loop: llm.request 钩子抛错：%s"):format(tostring(changed))
    end
    if type(changed) == "table" then
      for key, value in pairs(changed) do request[key] = value end
    end
  end

  -- 包可以在请求出去之前改它（换 api、塞 extra_body、改 base_url）：返回表就按
  -- 表覆盖，返回 nil 就照原样发。整段接管一次请求不在这里 —— 那是"换掉
  -- `agent.loop` 本身"的事，用 `package.loaded` 换模块比在这里留一个大口子清楚。
  local dispatch = package.loaded["dispatch"]
  if type(dispatch) == "table" and type(dispatch.has) == "function"
    and dispatch.has("llm.request") and type(dispatch.call) == "function" then
    local ok, changed = pcall(dispatch.call, "llm.request", { request = request })
    if not ok then
      return nil, ("agent.loop: llm.request 钩子抛错：%s"):format(tostring(changed))
    end
    if type(changed) == "table" then
      for key, value in pairs(changed) do request[key] = value end
    end
  end

  -- 包可以在请求出去之前改它（换 api、塞 extra_body、改 base_url）。返回表就按
  -- 表覆盖，返回 nil 就照原样发。整段接管一次请求不在这里 —— 那是"换掉
  -- `agent.loop` 本身"的事，用 `package.loaded` 换模块比在这里留一个大口子清楚。
  local dispatch = package.loaded["dispatch"]
  if type(dispatch) == "table" and type(dispatch.has) == "function"
    and dispatch.has("llm.request") and type(dispatch.call) == "function" then
    local ok, changed = pcall(dispatch.call, "llm.request", { request = request })
    if not ok then
      return nil, ("agent.loop: llm.request 钩子抛错：%s"):format(tostring(changed))
    end
    if type(changed) == "table" then
      for key, value in pairs(changed) do request[key] = value end
    end
  end

  -- 契约 5.5 的第二个参数和 api 实现读的 opts.on_event 都要接上。
  local summary, err = opts.llm.stream(request, on_event)
  if summary == nil then return nil, err end
  if #turn.calls == 0 and type(summary.tool_calls) == "table" then turn.calls = summary.tool_calls end
  if #turn.parts == 0 and type(summary.text) == "string" then turn.parts[1] = summary.text end
  -- 流里报过 usage 就用那片；收尾那份只在流里一个都没有时兜底，否则成本翻倍。
  if next(turn.usage) == nil and type(summary.usage) == "table" then
    add_usage(turn.usage, summary.usage)
  end
  turn.text = table.concat(turn.parts)
  return turn
end

local function record(opts, job)
  local value = job.value
  if job.co and not job.done then
    value = { text = "这一轮被停掉了，工具没有执行", ok = false }
  elseif type(value) ~= "table" then
    value = { text = tostring(value), ok = false }
  end
  local result = { id = job.call.id, name = job.call.name, ok = value.ok ~= false,
    text = type(value.text) == "string" and value.text or "" }
  emit(opts, { ev = "tool.end", name = result.name, id = result.id, ok = result.ok,
    body = result.text, ms = now() - job.started })
  return result, type(value.images) == "table" and value.images or {}
end

local function run_tools(opts, calls)
  local jobs, running = {}, 0
  for _, call in ipairs(calls) do
    local args, bad = arguments_of(call)
    emit(opts, { ev = "tool.start", name = call.name, args = args, id = call.id })
    local job = { call = call, started = now(), value = bad and { text = bad, ok = false } }
    if not bad then
      job.co = coroutine.create(function() return opts.tools.call(call.name, args, opts.ctx) end)
      running = running + 1
    end
    jobs[#jobs + 1] = job
  end

  -- 协程不是线程：只让愿意 yield 的工具交错跑，宿主调用仍然同步。
  while running > 0 and not stopping(opts) do
    for _, job in ipairs(jobs) do
      if job.co and not job.done then
        local ok, value = coroutine.resume(job.co)
        if not ok or coroutine.status(job.co) == "dead" then
          job.done, running = true, running - 1
          job.value = ok and value or { text = ("工具抛出：%s"):format(tostring(value)), ok = false }
        end
      end
    end
  end

  local results, images = {}, {}
  for _, job in ipairs(jobs) do
    local result, more = record(opts, job)
    results[#results + 1] = result
    for _, image in ipairs(more) do images[#images + 1] = image end
  end
  return results, images
end

local function append(opts, messages)
  local outcome, sink = opts.outcome, opts.sink
  for _, message in ipairs(messages) do
    outcome.new_messages[#outcome.new_messages + 1] = message
    -- 没有 session.append 时退回落内存，历史还是同一条。
    if not sink then opts.session.messages[#opts.session.messages + 1] = message end
  end
  local ok, err = true, nil
  if sink then ok, err = sink.append(opts.session, messages) end
  if not ok then error(("agent.run: 会话落盘失败：%s"):format(tostring(err)), 0) end
end

-- 一步：请求一次，把助手消息和工具结果写进历史。返回"还问吗"和停因。
local function step(opts, schemas)
  local turn, err = request_step(opts, schemas)
  local stop = stopping(opts)
  if turn == nil then
    if not stop then error(("agent.run: 第 %d 步请求失败：%s"):format(
      opts.outcome.steps + 1, tostring(err)), 0) end
    return false, stop
  end

  local outcome, message = opts.outcome, opts.message
  outcome.steps, outcome.text = outcome.steps + 1, turn.text
  add_usage(outcome.usage, turn.usage)
  if next(turn.usage) ~= nil then
    emit(opts, { ev = "usage", ["in"] = turn.usage.input,
      out = turn.usage.output, cached = turn.usage.cached })
  end

  local calls = turn.calls
  local batch = { message.assistant(turn.text ~= "" and turn.text or nil,
    #calls > 0 and calls or nil) }
  -- 停掉时给每个调用补一条"没跑"的结果，历史才闭合。
  if stop or #calls == 0 then
    for _, call in ipairs(stop and calls or {}) do
      batch[#batch + 1] = message.tool_result(call.id, call.name, "已取消，没有执行")
    end
    append(opts, batch)
    return false, stop
  end

  local results, images = run_tools(opts, calls)
  outcome.tool_calls = outcome.tool_calls + #results
  for _, result in ipairs(results) do
    batch[#batch + 1] = message.tool_result(result.id, result.name, result.text)
  end
  -- tool 消息只能带纯文本，工具产出的图片只能挂在随后的一条用户消息上。
  if #images > 0 then batch[#batch + 1] = message.user("", images) end
  append(opts, batch)
  return true, stopping(opts)
end

-- 压缩要的四件东西：判定、切分、摘要、替换。四件全在才返回一张表，
-- 缺一件就返回 nil —— 宁可不压，不能把历史改到一半。
local function compact_of(opts, explicit)
  if type(explicit) == "table" then return explicit end
  local plan = dep(opts, "compact.plan") or package.loaded["compact.plan"]
  local summary = package.loaded["compact.summary"]
  local apply = package.loaded["compact.apply"]
  if not (plan and summary and apply) then return nil end
  return { plan = plan, summary = summary, apply = apply }
end

-- 估一下历史占了多少 token。没有分词器，按字符数除 4：中英文混排的误差在
-- 同一个数量级，而压缩本来就是一个粗略的动作。宁可早一点压，不要等到 400。
local function estimate_tokens(messages)
  local chars = 0
  for _, message in ipairs(messages) do
    local body = message.content
    if type(body) == "string" then
      chars = chars + #body
    elseif type(body) == "table" then
      for _, part in ipairs(body) do
        if type(part) == "table" and type(part.text) == "string" then
          chars = chars + #part.text
        end
      end
    end
  end
  return math.floor(chars / 4)
end

-- 该压就压。压不成功也不报错：一次摘要失败不该让整回合停下来，历史原样就是
-- 最好的退路。但得 emit 一声，否则「为什么没压」事后没人查得出来。
local function compact_if_needed(opts)
  local kit = opts.compact
  if not kit then return false end
  local messages = opts.session.messages
  if type(messages) ~= "table" or #messages < 4 then return false end

  local get = opts.get
  local window = tonumber(get("context_window"))
  if not window or window <= 0 then return false end

  local tokens = estimate_tokens(messages)
  if not kit.plan.should(tokens, window, get("compact_percent")) then return false end

  local keep = tonumber(get("compact_keep_recent")) or 8
  local cut = kit.plan.plan(messages, keep)
  if not cut then return false end

  local head = {}
  for index = 1, cut.summarize do head[index] = messages[index] end

  local ok, body = pcall(function()
    local client = function(request, on_event)
      return opts.llm.stream {
        model = request.model, messages = request.messages,
        system = nil, tools = nil, on_event = on_event,
        base_url = get("base_url"), key = get("api_key"),
        max_tokens = get("max_output_tokens"),
        timeout = get("llm_timeout_secs"), idle_timeout = get("stream_idle_secs"),
    proxy = get("proxy"),
      }
    end
    local text = kit.summary.summary {
      messages = head, model = opts.model or get("model"), client = client,
    }
    return kit.apply.apply(messages, cut, text)
  end)

  if not ok then
    emit(opts, { ev = "compact.failed", reason = tostring(body) })
    return false
  end

  opts.session.messages = body
  opts.ctx.session.messages = body
  emit(opts, { ev = "compact", from = #messages, to = #body, summarized = cut.summarize })
  return true
end

--- 跑完一回合。-> { text, steps, tool_calls, usage, new_messages, stop }
---
--- `stop` 是 `"cancel"` / `"mission"` / nil，调用方靠它区分"说完了"和"被叫停"。
function M.run(args)
  local session = type(args) == "table" and args.session
  if type(session) ~= "table" or type(session.id) ~= "string" or session.id == "" then
    error("agent.run: 需要 { session = 带非空 id 的会话, prompt, settings }", 2)
  end
  if type(session.messages) ~= "table" then session.messages = {} end

  local opts = {
    session = session, deps = args.deps, cancel = args.cancel, mission = args.mission,
    on_event = args.on_event, system = args.system, model = args.model,
    outcome = { text = "", steps = 0, tool_calls = 0, usage = {}, new_messages = {} },
    ctx = { session = session, cwd = session.cwd, settings = args.settings, step = 0 },
  }
  opts.get = getter(args.settings)
  opts.message, opts.llm = dep(opts, "message", true), dep(opts, "llm", true)
  opts.tools, opts.sink = dep(opts, "tools"), dep(opts, "session.append")
  -- 压缩要的四件东西缺一件就整条不做：半套压缩会把历史改坏。
  opts.compact = compact_of(opts, args.compact)
  -- 工具表在回合一开头冻结：中途换表会让已发出的调用对不上号（settings 的 DEFERRED）。
  -- 系统提示词允许是函数：包集合变了（`pack.load` 的代际号变了）就要重算一遍，
  -- 而"怎么算"归调用方（`cli.main` 的 `system_for`），循环只负责在对的时候问一次。
  opts.system_text = type(opts.system) == "function" and opts.system() or opts.system
  -- 工具表在**这一步**开头冻结（契约 §2 原本写的是回合；改成步是"对话中途换包"
  -- 的全部所在）：中途换表会让模型已经看到的调用对不上号，但下一步是一次新请求。
  local schemas = opts.tools and opts.tools.schemas() or nil

  local stop, prompt = stopping(opts), args.prompt
  if not stop and prompt ~= nil then
    append(opts, { type(prompt) == "table" and prompt or opts.message.user(tostring(prompt), args.images) })
  end

  local packs = package.loaded["pack.load"]
  local generation = type(packs) == "table" and type(packs.generation) == "function"
    and packs.generation() or nil

  local again = true
  while again and not stop do
    -- 包集合变了就在这一步开头重算工具表和提示词：这正是"对话中途换包"的生效点。
    -- 放在请求之间而不是打断正在飞的请求和正在跑的工具 —— 那些在这一步里跑完，
    -- 而下一步是一次新请求，模型看到的是新的工具表。
    if type(packs) == "table" and type(packs.generation) == "function" then
      local now = packs.generation()
      if generation ~= nil and now ~= generation then
        generation = now
        if type(opts.refresh) == "function" then pcall(opts.refresh) end
        if type(opts.system) == "function" then opts.system_text = opts.system() end
        schemas = opts.tools and opts.tools.schemas() or nil
        emit(opts, { ev = "packs", generation = now,
          tools = opts.tools and #opts.tools.names() or 0 })
      end
      generation = now
    end
    -- 压缩在请求之前判一次：等到请求超了窗口就发不出去了。
    compact_if_needed(opts)
    again, stop = step(opts, schemas)
    opts.ctx.step = opts.outcome.steps
  end

  emit(opts, { ev = "turn.end", steps = opts.outcome.steps,
    tool_calls = opts.outcome.tool_calls })
  opts.outcome.stop = stop
  return opts.outcome
end

return M
