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

-- 最近一次真实请求的 prompt token，按会话记。
--
-- 字符估算是会漂的：工具回显里中文和 ASCII 混排，除 4 能差出一个数量级。而
-- provider 每一个响应都告诉我们真实值 —— 旧版 nguruvilu 就是这么做的
-- （`last_prompt_tokens = out.usage.input`），注释里写着"估算在 tool output 上
-- 漂得厉害"。压缩是唯一需要准确数字的地方，所以这里把它留下来。
local measured = {}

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
  -- 流式正文也落盘：事件驱动，每攒够 ~400 字符写一条 partial 记录（同一 turn 的
  -- 最终 assistant 消息一到就作废）。这样切走再切回来/刷新能看见正在吐的那段。
  local partial_id = ("p%d-%d"):format(os.time(), math.random(100000, 999999))
  local queued = 0
  local function flush_partial()
    local sink = opts.sink
    if type(sink) ~= "table" or type(sink.partial) ~= "function" then return end
    pcall(sink.partial, opts.session, partial_id, table.concat(turn.parts), turn.thinking or "")
  end
  local function on_event(event)
    -- 先看停再看内容：按下停止之后到的那一帧不该再进历史。
    if stopping(opts) then return nil, "stop" end
    local kind = event.kind
    if kind == "text" then
      turn.parts[#turn.parts + 1] = event.delta
      queued = queued + #(event.delta or "")
      emit(opts, { ev = "text", delta = event.delta })
    elseif kind == "thinking" then
      -- 顺手攒起来：这一轮的思考要随这条助手消息一起落盘。
      turn.thinking = (turn.thinking or "") .. (event.delta or "")
      queued = queued + #(event.delta or "")
      emit(opts, { ev = "thinking", delta = event.delta })
    elseif kind == "tool_call" then
      turn.calls[#turn.calls + 1] = event
    elseif kind == "usage" then
      add_usage(turn.usage, event)
    end
    if queued >= 400 then
      queued = 0
      flush_partial()
    end
    return true
  end

  local get = opts.get
  -- 设置先于 session.model：model 是立刻生效的键（settings 的 IMMEDIATE）。
  -- 这一轮用哪家 / 哪个模型 / 哪把 key：交给 settings.route 统一算。
  -- 会话自己点名的排最前，环境变量只兜底（v1 的"env 盖一切"是 bug）。
  local store = package.loaded["settings"]
  local route = {}
  if type(store) == "table" and type(store.route) == "function" then
    local ok, got = pcall(store.route, opts.session and opts.session.id or nil)
    if ok and type(got) == "table" then route = got end
  end

  local request = {
    model = opts.model or (route.model ~= "" and route.model) or get("model") or opts.session.model,
    messages = opts.session.messages, system = opts.system_text, tools = schemas,
    base_url = route.base_url or get("base_url"), key = route.key or get("api_key"),
    -- 这一轮走哪种协议（llm.stream 按 api_name 选 llm.api/*）：
    -- 以前没传，于是全都落回默认的 openai-completions —— Anthropic / Responses / Gemini 白写。
    api_name = route.api,
    reasoning_effort = get("reasoning_effort"),
    extra_body = get("extra_body"),
    max_tokens = get("max_output_tokens"),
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
  turn.partial_id = partial_id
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
  if type(turn.usage.input) == "number" and turn.usage.input > 0 then
    measured[opts.session.id] = turn.usage.input
  end
  if next(turn.usage) ~= nil then
    emit(opts, { ev = "usage", ["in"] = turn.usage.input,
      out = turn.usage.output, cached = turn.usage.cached })
  end

  local calls = turn.calls
  local batch = { message.assistant(turn.text ~= "" and turn.text or nil,
    #calls > 0 and calls or nil, turn.thinking) }
  -- 最终助手消息带上流式草稿的 id：落盘后读的时候，同 turn 的 partial 就作废。
  if type(turn.partial_id) == "string" then batch[1].turn = turn.partial_id end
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
-- 压缩策略：一个入口，不是四个零件。
--
-- 上一版这里凑的是 plan/summary/apply 三件套，流程本身（判定→切分→摘要→应用）
-- 还写死在循环里，于是包能换零件、换不了做法。现在取的是 `compact.strategy`，
-- 它有默认实现（就是那四步），也可以被包整只换掉。
local function compact_of(opts, explicit)
  if type(explicit) == "table" and type(explicit.run) == "function" then return explicit end
  local strategy = dep(opts, "compact.strategy") or package.loaded["compact.strategy"]
  if type(strategy) ~= "table" or type(strategy.run) ~= "function" then return nil end
  return strategy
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
-- 窗口取哪个数：模型的真实窗口优先，设置只能往小里改。
--
-- 上一版直接信任 `settings.context_window`。本机那一条写着 1048576，而
-- deepseek 的真实窗口是 128k —— 阈值被抬到 786k token，压缩**从来没触发过**。
-- 宁可早压一次（多花一次摘要），不要等到厂商回 400（整轮发不出去）。
local function window_of(opts)
  local get = opts.get
  local configured = tonumber(get("context_window"))
  -- 用户明确写的那一个说了算。他换过模型、或者知道某个网关卖的是 1M，
  -- 而 `window` 那张表是照厂商文档手抄的保守估计 —— 拿它去压小用户写下的
  -- 数字，等于把"这个模型到底多大"这个问题从用户手里抢走。
  -- 表只在用户没写时才当兜底。返回第二个值是"这个数是谁说的"，进事件里。
  if configured and configured > 0 then return configured, "设置" end
  local known = package.loaded["window"]
  if type(known) == "table" and type(known.of) == "function" then
    local guess = known.of(opts.model or get("model"))
    if type(guess) == "number" and guess > 0 then return guess, "模型表" end
  end
  return nil, nil
end

-- 该压就压。压不成功也不报错：一次摘要失败不该让整回合停下来，历史原样就是
-- 最好的退路。但得 emit 一声，否则「为什么没压」事后没人查得出来。
local function compact_if_needed(opts)
  local strategy = opts.compact
  if type(strategy) ~= "table" or type(strategy.run) ~= "function" then return false end

  local messages = opts.session.messages
  if type(messages) ~= "table" or #messages < 4 then return false end

  local estimate = package.loaded["compact.estimate"]
  if type(estimate) ~= "table" then return false end

  local get = opts.get
  local window, window_from = window_of(opts)
  if not window then return false end

  -- token 数：真实值和估算取大的那个。
  --
  -- 真实值（provider 报的 prompt token）只描述**上一次请求**，而请求之后历史
  -- 又长了（一次 bash 回显就能长几十万）。所以它只能当"下限"用：真值比估算大
  -- （估低过）时以真值为准，估算更大时说明历史确实又长了，以估算为准。两个都
  -- 偏小的方向只有一个后果 —— 请求发不出去。
  local guess = estimate.total(messages)
  local real = measured[opts.session.id]
  local tokens = (type(real) == "number" and real > guess) and real or guess

  -- 窗口要扣掉输出预留：window 覆盖 prompt + completion，而这一次请求还得留够
  -- max_output_tokens 给回复。不扣的话，按 75% 触发时留给输出的那一段已经没了。
  local reserve = tonumber(get("max_output_tokens")) or 0
  if reserve < 0 then reserve = 0 end
  reserve = math.min(reserve, math.floor(window / 2))
  local usable = window - reserve
  if usable < 1024 then usable = window end

  local percent = tonumber(get("compact_percent")) or 75
  local line = usable * math.min(percent, 95) / 100
  local share = tokens / usable

  -- 梯子第一层：压力不大就什么都不做。旧版与 DSH 都是 35% 以下不动 ——
  -- 窗口还有地方的时候，让模型真的看到那 200 KB 的构建输出是有价值的。
  if share < 0.35 then return false end

  -- 梯子第二层：先剪枝。便宜、可逆、不叫模型；剪完重测，够用就不摘要。
  local prune = package.loaded["compact.prune"]
  if share < percent / 100 and type(prune) == "table" and type(prune.prune) == "function" then
    local output = package.loaded["settings"] and get("tool_output") or nil
    local head = tonumber(type(output) == "table" and output.head_chars) or 4000
    local tail = tonumber(type(output) == "table" and output.tail_chars) or 1000
    local pruned, report = prune.prune(messages, { head_chars = head, tail_chars = tail })
    if type(report) == "table" and (report.pruned or 0) > 0 then
      opts.session.messages = pruned
      opts.ctx.session.messages = pruned
      messages = pruned
      measured[opts.session.id] = nil
      tokens = estimate.total(pruned)
      emit(opts, { ev = "prune", pruned = report.pruned, saved_chars = report.saved,
        tokens = tokens, window = usable })
      if tokens < line then return false end
    end
  end

  -- 梯子第三层：摘要压缩。
  if tokens < line then return false end

  -- 旧摘要 → 增量更新（在旧交接单上补）；没有就新建。这是避免"摘要套摘要"的关键。
  local apply = package.loaded["compact.apply"]
  local previous, version
  local first = messages[1]
  if type(apply) == "table" and type(apply.previous) == "function"
    and type(first) == "table" and first.role == "user" then
    local found, body = apply.previous(first.content)
    if found then previous, version = body, found end
  end

  local out, report = strategy.run {
    messages = messages,
    tokens = tokens,
    window = window,
    percent = get("compact_percent"),
    keep_tokens = tonumber(get("compact_keep_tokens")),
    chunk_tokens = tonumber(get("compact_chunk_tokens")),
    model = opts.model or get("model"),
    previous = previous,
    version = version,
    client = function(request, on_event)
      -- 和主请求走同一条路：协议 / 地址 / key 都从 settings.route 拿，
      -- 否则 Anthropic 那家压缩时会拿 openai 形状发过去直接 400。
      local store = package.loaded["settings"]
      local r = {}
      if type(store) == "table" and type(store.route) == "function" then
        local ok, got = pcall(store.route, opts.session and opts.session.id or nil)
        if ok and type(got) == "table" then r = got end
      end
      return opts.llm.stream {
        model = request.model, messages = request.messages,
        system = nil, tools = nil, on_event = on_event,
        api_name = r.api,
        base_url = r.base_url or get("base_url"), key = r.key or get("api_key"),
        max_tokens = get("max_output_tokens"),
        timeout = get("llm_timeout_secs"), idle_timeout = get("stream_idle_secs"),
        proxy = get("proxy"),
      }
    end,
  }

  if type(out) ~= "table" then
    -- 离得还近就不刷屏；超过一半窗口还没压成才值得说一句。
    if tokens >= window * 50 / 100 then
      emit(opts, { ev = "compact.skipped", reason = tostring(report),
        tokens = tokens, window = window, window_from = window_from })
    end
    return false
  end

  -- 先落盘再说：记录的描述对象是**压缩之前**的 messages，所以必须在覆盖之前算。
  local recorder = package.loaded["compact.record"]
  local session_mod = package.loaded["session"]
  if type(recorder) == "table" and type(session_mod) == "table"
    and type(session_mod.append_compaction) == "function"
    and type(report) == "table" and type(report.plan) == "table" then
    local entry = recorder.entry(messages, report.plan, report.summary or "", {
      version = report.version, tokens_before = tokens, tokens_after = report.tokens_after,
    })
    if entry then
      local wrote, write_err = session_mod.append_compaction(opts.session.id, entry)
      if not wrote then
        -- 记不上账不该让这一轮停下来，但必须说出来：下一次启动看不到这条记录，
        -- 会按未压缩的全量历史重放。
        emit(opts, { ev = "compact.record_failed", reason = tostring(write_err) })
      end
    end
  end

  opts.session.messages = out
  opts.ctx.session.messages = out
  -- 那个测量已经不描述新 prompt 了，留着会让下一次判定用过期的数。
  measured[opts.session.id] = nil
  emit(opts, {
    ev = "compact", from = #messages, to = #out,
    version = report and report.version or nil,
    summarized = report and report.summarized or nil,
    pinned = report and report.pinned or nil,
    tokens_before = report and report.tokens_before or tokens,
    tokens_after = report and report.tokens_after or nil,
  })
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
