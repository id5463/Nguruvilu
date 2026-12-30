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
--
-- 这张表活到进程退出（它是模块级的），所以必须有清理路径：`--serve` 一个进程会
-- 跑很多条对话，会话被删掉之后它的那一项永远留着 —— 而旧版连"写进去"都只在
-- 压缩发生时顺手清一下，等于只增不减。这里给了两条：条目数到上限时按写入先后
-- 淘汰最旧的那几个（被淘汰的会话只是回到"用估算值"，那本来就是这里的兜底），
-- 以及压缩把历史改写过之后照旧就地清（那个数已经不描述新 prompt 了）。
local measured = {}
local measured_anchor = {}  -- 该 usage 对应的请求消息数（锚点下标）：之前消息已含在 usage 里
local measured_order = {}
local MEASURED_KEEP = 64

-- 懒加载 compact.measure（DSH 的压缩预算 + usage 锚点尾随增量口径）。
local function measure_of()
  local module = package.loaded["compact.measure"]
  if type(module) == "table" then return module end
  local ok, loaded = pcall(require, "compact.measure")
  if ok and type(loaded) == "table" then return loaded end
  return nil
end

local function measured_set(id, value, anchor)
  if type(id) ~= "string" or id == "" then return end
  if value == nil then
    measured[id] = nil
    measured_anchor[id] = nil
    for index = #measured_order, 1, -1 do
      if measured_order[index] == id then table.remove(measured_order, index) end
    end
    return
  end
  if measured[id] == nil then
    -- 只在"新出现"时记一次先后：同一个会话反复写不该把它顶到队尾，否则一条长
    -- 对话会把别人挤出去、自己反而永远留着。
    measured_order[#measured_order + 1] = id
  end
  measured[id] = value
  measured_anchor[id] = anchor
  while #measured_order > MEASURED_KEEP do
    local oldest = table.remove(measured_order, 1)
    if oldest ~= nil and oldest ~= id then
      measured[oldest] = nil
      measured_anchor[oldest] = nil
    end
  end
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
  -- `host.json_decode` 解析失败时是**抛**不是返回 nil,"err"（见 lua/session.lua 的同一条
  -- 注释）。一段被截断的 arguments —— 取消正好落在拼装一半、网关中途断流、模型自己写了
  -- 半个 JSON —— 抛出去就会把整轮对话连历史一起打断：模型连"我那个调用参数坏了"都看不到。
  -- 这里接住并交给 run_tools，它会补一条 ok=false 的 tool 结果，历史闭合、下一轮照常继续。
  local ok, args = pcall(host.json_decode, raw)
  if not ok then
    return nil, ("参数不是合法 JSON：%s（%s）"):format(raw, tostring(args))
  end
  if type(args) ~= "table" then return nil, ("参数不是 JSON 对象：%s"):format(raw) end
  return args
end

-- 重试次数：`llm_retry_times` 是内核从 v2 起就有的键（settings.lua DEFAULTS 里写着
-- "0 = 不重试"，默认 2）。`network.retryAttempts` 是 v1 与设置页留下的另一个名字 ——
-- 设置页「连接」分区还挂着它的输入框（ui/src/components/Settings.tsx，标着"无读取方"），
-- 于是用户改了界面上那一个永远不生效。同一个旋钮两个名字不是 bug，**只写不读才是**。
--
-- 两个都读，但顺序不能简单地"新的优先"：`llm_retry_times` 在 DEFAULTS 里有值（2），
-- 真实装配下 get() 永远不会给它 nil —— 只有"和内置默认不一样"才证明用户真的写过它。
-- 而 `network.retryAttempts` 没有默认值，出现即用户写的。所以：
--   改过的 llm_retry_times  >  network.retryAttempts  >  默认 2
-- 只写了一个键的两种常见情况都对；两个都写且 llm_retry_times 恰好等于默认的 2 时，
-- 按 legacy 那个算（这里没法区分"写了 2"和"没写"，选更可能的那一种）。
-- 上限 6 与重试语义（只在"一个字都没收到"时重来）不跟着变。
--
-- "内置默认"不在这里写死 2：settings.DEFAULTS 才是那个数的唯一出处（改了那边这里
-- 要跟着改就又是一份会漂的拷贝）。拿不到 settings 时（探针里的裸 get）退回 2。
-- 读到一次就记住：DEFAULTS 是静态表，而 defaults() 每次都要深拷贝一整份设置。
local retry_default_cache
local function retry_default()
  if retry_default_cache ~= nil then return retry_default_cache end
  local store = package.loaded["settings"]
  if type(store) == "table" and type(store.defaults) == "function" then
    local ok, defaults = pcall(store.defaults)
    local n = ok and type(defaults) == "table" and defaults.llm_retry_times
    if type(n) == "number" then
      retry_default_cache = n
      return n
    end
  end
  return 2
end

local function retries_of(get)
  local clamp = function(n) return math.max(0, math.min(6, math.floor(n))) end
  local modern = tonumber(get("llm_retry_times"))
  local legacy = tonumber(get("network.retryAttempts"))
  local fallback = retry_default()
  if modern ~= nil and modern ~= fallback then return clamp(modern) end
  if legacy ~= nil then return clamp(legacy) end
  if modern ~= nil then return clamp(modern) end
  return clamp(fallback)
end

-- 重试之间睡多久。旧版写死 `1000 * attempt`（1s、2s、3s…），`network.retryBackoffMs`
-- 是设置页上给这个旋钮的名字 —— 填了就用它（仍按 attempt 倍乘，和旧行为同形），
-- 填 0 是合法值 = 不要睡（本机网关、限流时等一秒都嫌多）。
-- 只在填了数字时才覆盖：没填或不是数字时保持旧版 1s×attempt —— 一个笔误不该把
-- 退避静默变成 0（那会让 429/5xx 被连打）。
-- 只管网络重试这一条路：下面"只思考没正文"降 effort 的那条重试不是网络问题，
-- 它的 500ms 基线不跟着这个键走。
local function backoff_ms(get, attempt)
  local base = tonumber(get("network.retryBackoffMs"))
  if base and base >= 0 then return math.floor(base * attempt) end
  return 1000 * attempt
end

-- 请求总超时：`llm_timeout_secs` 是内核读的那个（DEFAULTS 里没有默认值 = 交给
-- 宿主），`network.requestTimeoutSecs` 是设置页上的另一个名字。同样两个都认，
-- `llm_timeout_secs` 优先；写 0 / 负数对它没意义（宿主那边 `Duration::from_secs(0)`
-- 会让每个请求立刻超时），所以非正数一律当没写。
local function timeout_of(get)
  local secs = tonumber(get("llm_timeout_secs"))
  if not (secs and secs > 0) then secs = tonumber(get("network.requestTimeoutSecs")) end
  if secs and secs > 0 then return secs end
  return nil
end

local function request_step(opts, schemas, idle_override, effort_override)
  local turn = { parts = {}, calls = {}, usage = {} }
  -- 这一轮有没有"给出过东西"（正文或工具调用）：请求重试只在还没有可见产出时做，
  -- 否则界面/历史会出现重复的正文。
  --
  -- 思考帧不算产出：思考到一半连接被掐（peer closed connection / TLS unexpected-eof /
  -- stream stalled）时，会话里还没写任何 assistant 消息，重发一次既不会重复显示，
  -- 也不会污染历史。以前把思考也算"收到过帧"，于是一次中途断流就把整轮判死（桌面
  -- s1797707528：思考 547 字截在半句，随后 agent.run: 第 33 步请求失败 … unexpected-eof）。
  local got_output = false
  -- 流式正文也落盘：事件驱动，每攒够 ~400 字符写一条 partial 记录（同一 turn 的
  -- 最终 assistant 消息一到就作废）。这样切走再切回来/刷新能看见正在吐的那段。
  local partial_id = ("p%d-%d"):format(os.time(), math.random(100000, 999999))
  local queued = 0
  -- 草稿写不下去不该打断正在吐的正文（那才是主要产出），但**也不能一句都不留**：
  -- 以前这里 `pcall` 把返回值整个丢掉，磁盘满/权限/会话目录被删时界面看起来一切
  -- 正常，只是"切走再回来草稿没了"—— 而草稿正是这条路径唯一的用途，事后没人查得
  -- 出它从什么时候开始不写的。所以失败留一行日志（host.log 是仓库里已有的写法，
  -- 见 cli/main.lua 的"切包失败"；没有 host.log 的宿主退回 stderr）。
  -- 只在第一次失败时说一声：每 400 字一条日志会把 stderr 刷满，而原因不会变。
  local partial_failed = false
  local function flush_partial()
    local sink = opts.sink
    if type(sink) ~= "table" or type(sink.partial) ~= "function" then return end
    local ok, wrote, why = pcall(sink.partial, opts.session, partial_id,
      table.concat(turn.parts), turn.thinking or "")
    if ok and wrote then return end
    if partial_failed then return end
    partial_failed = true
    local text = ("agent.loop: 流式草稿写不下去（%s）：%s"):format(
      tostring(partial_id), ok and tostring(why) or tostring(wrote))
    if type(host.log) == "function" then
      host.log { level = "warn", text = text }
    else
      io.stderr:write("[warn] " .. text .. "\n")
      io.stderr:flush()
    end
  end
  local function on_event(event)
    -- 先看停再看内容：按下停止之后到的那一帧不该再进历史。
    if stopping(opts) then return nil, "stop" end
    local kind = event.kind
    if kind == "text" or kind == "tool_call" then got_output = true end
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

  -- 输出上限再按剩余窗口动态封顶：估算器（字符/4）对代码/LaTeX 会低估，紧贴窗口
  -- 发请求就是 HTTP 400 invalid_request_error（服务端 s1797667328：预估 697,211 +
  -- max_output_tokens 302,400 ≈ 999.6k/1M，真实 token 一超就整轮不回复）。
  -- 估算值乘 1.25 留低估余量、再留 5% 窗口；只在会贴着窗口时才把 max_tokens 压小。
  local max_tokens = tonumber(get("max_output_tokens"))
  if max_tokens and max_tokens > 0 then
    local window = tonumber(get("context_window"))
    if not (window and window > 0) then
      local table_mod = package.loaded["window"]
      if type(table_mod) == "table" and type(table_mod.of) == "function" then
        local guess = table_mod.of(opts.model or get("model"))
        if type(guess) == "number" and guess > 0 then window = guess end
      end
    end
    local estimate = package.loaded["compact.estimate"]
    if window and window > 0 and type(estimate) == "table" and type(estimate.total) == "function" then
      local measure = measure_of()
      local used
      if measure and type(measure.tokens) == "function" then
        used = measure.tokens(opts.session.messages, estimate,
          measured[opts.session.id], measured_anchor[opts.session.id])
      else
        used = tonumber(estimate.total(opts.session.messages)) or 0
        local real = measured[opts.session.id]
        if type(real) == "number" and real > used then used = real end
      end
      if used > 0 then
        local margin = math.max(4096, math.floor(window * 0.05))
        -- 不要再给 used 乘 1.25：compact 的 usable = window - reserve - margin 已经预留过
        -- reserve 和 5% 余量；再乘 1.25 会在长上下文里把 cap 算成负数、被 1024 下限兜成
        -- max_tokens=1024 —— 思考刚写 3~4k 字符就 finish_reason=length、正文为空。
        -- 按 window - used - margin 封顶时，used=usable 正好还剩 reserve 的输出预算。
        local cap = math.floor(window - used - margin)
        if cap < 16384 then cap = math.min(max_tokens, 16384) end
        if max_tokens > cap then max_tokens = cap end
      end
    end
  end

  -- 这次请求实际包含多少条消息：provider 报的 usage 只覆盖到这里，之后新增的才是尾随增量。
  turn.anchor = #opts.session.messages

  local request = {
    model = opts.model or (route.model ~= "" and route.model) or get("model") or opts.session.model,
    messages = opts.session.messages, system = opts.system_text, tools = schemas,
    base_url = route.base_url or (((route.provider == "legacy" or route.provider == "") and get("base_url")) or nil),
    -- 选了某家 provider 之后不能拿 legacy 的平铺 api_key 顶替（那是另一家网关的 key，打过去是 401）：
    -- 只有没选 provider（legacy）时才回退到 settings.api_key。
    key = route.key or (((route.provider == "legacy" or route.provider == "") and get("api_key")) or nil),
    -- 这一轮走哪种协议（llm.stream 按 api_name 选 llm.api/*）：
    -- 以前没传，于是全都落回默认的 openai-completions —— Anthropic / Responses / Gemini 白写。
    api_name = route.api,
    reasoning_effort = effort_override or get("reasoning_effort"),
    extra_body = get("extra_body"),
    max_tokens = max_tokens,
    timeout = timeout_of(get), idle_timeout = idle_override or get("stream_idle_secs"),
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

  -- 契约 5.5 的第二个参数和 api 实现读的 opts.on_event 都要接上。
  local summary, err = opts.llm.stream(request, on_event)
  if summary == nil then return nil, err, got_output end
  if #turn.calls == 0 and type(summary.tool_calls) == "table" then turn.calls = summary.tool_calls end
  if #turn.parts == 0 and type(summary.text) == "string" then turn.parts[1] = summary.text end
  -- 流里报过 usage 就用那片；收尾那份只在流里一个都没有时兜底，否则成本翻倍。
  if next(turn.usage) == nil and type(summary.usage) == "table" then
    add_usage(turn.usage, summary.usage)
  end
  turn.text = table.concat(turn.parts)
  turn.partial_id = partial_id
  -- 收尾原因（stop / length / tool_calls…）：用来区分"正常说完了"和"输出预算被思考吃光"。
  turn.stop = type(summary.stop) == "string" and summary.stop or nil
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

-- 「额度用完了」不是"再来一次可能好"：它是**硬闸**，而且回显里带重置时间
-- （commandcode：`HTTP 429：You've reached your weekly usage limit for your plan.
-- Your limit resets at 2026-12-24T12:29:09.490Z.`）。这类 429 重试只是白睡 + 白打
-- 网关（旧行为：sleep 1s/2s 各一次、再报同一句原文）。判成不重试、直接报错，并把
-- "什么时候能再用 / 下一步怎么办"单独说一句。
local QUOTA_PATTERNS = {
  "weekly usage limit", "usage limit", "out of credits", "insufficient credits",
  "credit balance", "quota exceeded", "exceeded your current quota", "insufficient_quota",
  "billing", "your plan", "plan limit", "upgrade your plan", "not_in_plan",
  -- 别拿裸 `plan` 当判据：`planning`/`explain` 之类会误中（预算和计划都叫 plan）。
}
local function quota_exhausted(err)
  local text = tostring(err or ""):lower()
  for _, needle in ipairs(QUOTA_PATTERNS) do
    if text:find(needle, 1, true) then return true end
  end
  return false
end

-- 从错误的原文里抠出"什么时候重置"（各家写法：resets at <ISO>、retry-after）。
-- 拿不到就是 nil：宁可不说，也别瞎说一个时间。
local function quota_reset_of(err)
  local text = tostring(err or "")
  return text:match("resets?[^%d]*(%d%d%d%d%-%d%d%-%d%dT[%d:%.%-+%w]+Z?)")
    or text:match("retry%-after%s*[:%s]*([%d%.]+)")
end

-- 请求失败时哪些错值得重试：空等/断流/连接被掐/限流/网关 5xx 都属于"再来一次
-- 可能好"。400/401/403/上下文超限这类属于请求本身的问题，重试只会拖时间。
local function transient_llm_error(err)
  local text = tostring(err or ""):lower()
  for _, needle in ipairs({
    "no response within", "stream stalled", "timeout", "timed out",
    "connection", "reset", "broken pipe", "unexpected eof", "unexpected-eof",
    "peer closed", "close_notify", "decoding response body", "temporarily",
    "try again", "overloaded", "too many requests", "rate limit", "rate_limit",
    "http 429", "http 500", "http 502", "http 503", "http 504", "http 529", "bad gateway",
    "service unavailable",
    -- 压测里大量真实错误是这些写法，旧名单一个都不命中 → 0 次重试直接中止：
    --   "client error (Connect): tls handshake eof"（工具刚执行完，下一次请求发送失败）
    --   "client error (SendRequest): ..."（不一定带 connection 字样）
    "tls handshake", "handshake", "connect", "sendrequest", "send request", "client error (",
    " eof", "http2", "channel closed", "the model provider failed", "failed while generating",
    -- 「请求/流的总时间预算用尽」是宿主 `host/net/stream.rs` 自己的 deadline 打的
    -- （`requestTimeoutSecs` / `llm_timeout_secs`，默认 300s）：网关吞掉一次长请求
    -- 或抖动时，它常常一次就是 300 秒。以前不认这条 → 直接判死整轮；实测 5 个
    -- 子代理在网关抖动的那一秒全部同一句死掉（`第 N 步请求失败：… total time budget`），
    -- 其实重试一次就活。和 "no response within" 同一个性质。
    "total time budget",
  }) do
    if text:find(needle, 1, true) then return true end
  end
  return false
end

-- 重试用更大的空闲超时：用户设的 stream_idle_secs（常见 30s）在大 prompt 的
-- 首字节等待上可能不够 —— 30s 没来首字就判死会把一整段对话打断。
local function retry_idle_seconds(base, attempt)
  local b = type(base) == "number" and base > 0 and base or 30
  return math.min(300, math.max(b * (attempt + 1), 60 * attempt))
end

-- 一步：请求一次，把助手消息和工具结果写进历史。返回"还问吗"和停因。
-- 可重试的请求失败在这里重试（默认 2 次，llm_retry_times / network.retryAttempts 可改）：只在"一个字都
-- 没收到"时重试，已有流式正文就不重来（避免界面重复）。
-- 只思考没正文时降一档 reasoning_effort：max → high → medium → low。设置本来就没写
-- （nil/空）或已是 low 的，返回 nil 表示不覆盖请求里的值。
local function lower_effort(effort, tries)
  if type(effort) ~= "string" or effort == "" then return nil end
  local low = effort:lower()
  if low == "max" then return tries <= 1 and "high" or "medium" end
  if low == "high" then return tries <= 1 and "medium" or "low" end
  if low == "medium" then return "low" end
  return effort
end

local function step(opts, schemas)
  local retries = retries_of(opts.get)
  local base_idle = tonumber(opts.get("stream_idle_secs"))
  local base_effort = opts.get("reasoning_effort")
  local turn, err, got_output, stop
  local attempt = 0
  local effort_override = nil
  while true do
    turn, err, got_output = request_step(opts, schemas,
      attempt > 0 and retry_idle_seconds(base_idle, attempt) or nil, effort_override)
    stop = stopping(opts)
    if stop then break end
    if turn == nil then
      if quota_exhausted(err) then break end
      if attempt >= retries or got_output or not transient_llm_error(err) then break end
      attempt = attempt + 1
      local wait_ms = backoff_ms(opts.get, attempt)
      emit(opts, { ev = "llm.retry", attempt = attempt, reason = tostring(err),
        wait_ms = wait_ms, idle_secs = retry_idle_seconds(base_idle, attempt) })
      if type(host.sleep) == "function" then host.sleep(wait_ms) end
    else
      -- 只思考没正文：思考中途被长度/断流砍断、一个字正文都没出来时重试（降一档 effort）。
      local empty = #turn.calls == 0 and (turn.text == nil or turn.text:match("^%s*$") ~= nil)
      if not empty then break end
      if attempt >= retries then break end
      attempt = attempt + 1
      local next_effort = lower_effort(base_effort, attempt)
      effort_override = next_effort
      local wait_ms = 500 * attempt
      emit(opts, { ev = "llm.retry", attempt = attempt,
        reason = ("思考中断，只输出思考、没有正文（stop=%s，思考 %d 字符）"):format(
          tostring(turn.stop or "?"), #tostring(turn.thinking or "")),
        wait_ms = wait_ms, effort = next_effort or tostring(base_effort or "（默认）") })
      if type(host.sleep) == "function" then host.sleep(wait_ms) end
    end
  end
  if turn == nil then
    if not stop then
      if quota_exhausted(err) then
        local reset = quota_reset_of(err)
        error(("agent.run: 第 %d 步请求失败 —— 额度用完了，重试也没用：%s%s"):format(
          opts.outcome.steps + 1, tostring(err),
          reset ~= nil and ("（额度会在 " .. reset .. " 重置；换一家 provider 或升级 plan 可继续）") or
            "（换一家 provider 或升级 plan 可继续）"), 0)
      end
      error(("agent.run: 第 %d 步请求失败：%s"):format(
        opts.outcome.steps + 1, tostring(err)), 0)
    end
    return false, stop
  end
  if not stop and #turn.calls == 0 and (turn.text == nil or turn.text:match("^%s*$") ~= nil) then
    error(("agent.run: 第 %d 步模型只输出了思考、没有正文（stop=%s，思考 %d 字符）。"
      .. "把 max_output_tokens 调大（openai-completions 现在会把它发给网关），或把 reasoning_effort 调低再试"):format(
      opts.outcome.steps + 1, tostring(turn.stop or "?"), #tostring(turn.thinking or "")), 0)
  end

  local outcome, message = opts.outcome, opts.message
  outcome.steps, outcome.text = outcome.steps + 1, turn.text
  add_usage(outcome.usage, turn.usage)
  if type(turn.usage.input) == "number" and turn.usage.input > 0 then
    measured_set(opts.session.id, turn.usage.input, turn.anchor)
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
    -- 停止（取消 / mission 挂起）时如果连一句正文、一个工具调用都还没产出来，就别落
    -- 一条空助手消息：它只会变成界面上的空白回复（思考到一半按停止就会这样；桌面
    -- s1797707528 与服务端 s1797667328 里那些 reasoning 很短/为 0 的"空回复"全是这条路）。
    -- 有正文就照常落（保留已说出的半截回答），有工具调用也照常落并补"已取消，没有执行"。
    if stop and #calls == 0 and (turn.text == nil or turn.text:match("^%s*$") ~= nil) then
      return false, stop
    end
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
  -- 用户明确写的那一个说了算（他知道自己的网关卖多大；手抄模型表是保守估计，
  -- 拿它去压小用户写下的数字等于把"这个模型到底多大"从用户手里抢走）。
  -- 上一版先信模型表、把 settings 压成"只能往小改"——结果所有已知模型都被
  -- 按手抄表缩了水（claude 200k、deepseek/gpt/qwen…128k），用户写 1M 也被盖掉。
  -- 这里恢复成：settings.context_window > 0 就用它；没有才回退模型表。
  if configured and configured > 0 then return configured, "设置" end
  local table_mod = package.loaded["window"]
  if type(table_mod) == "table" and type(table_mod.of) == "function" then
    local guess, from = table_mod.of(opts.model or get("model"))
    if type(guess) == "number" and guess > 0 then
      return guess, (from == "reported" and "实测" or "模型表")
    end
  end
  return nil, nil
end

-- 发请求前的硬保证（L3b/L4）：摘要失败或压完仍装不下时，确定性截断最早的消息 ——
-- 不叫模型，丢最早的非保护消息直到 estimate.total(kept) <= usable，用一段占位摘要替它们。
-- 保住：第一条（任务原话）、msg.pin==true 的、最后 keep_recent 条。
-- 返回 kept, { dropped, tokens_after, window, window_from }；连一条都丢不得时返回 nil。
local function fit_messages(opts, messages, estimate, usable, window, window_from, reason, facts)
  -- 滤掉上一次兜底留下的占位 user：否则 protected[1] 保护的是旧占位，真任务在第 2 位
  -- 失去保护被丢，同时每次再前插一个新占位（s1797707528 连续 21 次 fallback 叠占位的源头）。
  local real = {}
  for _, item in ipairs(messages) do
    local content = type(item) == "table" and item.content or nil
    local old_ph = type(item) == "table" and item.role == "user" and type(content) == "string"
      and content:find("〔窗口超限：摘要失败", 1, true) == 1
    if not old_ph then real[#real + 1] = item end
  end
  messages = real
  local n = #messages
  if n == 0 then return nil, { dropped = 0, tokens_after = 0 } end
  local message = opts.message
  if type(message) ~= "table" or type(message.user) ~= "function" then
    return nil, { dropped = 0, tokens_after = estimate.total(messages) }
  end
  local keep_recent = 8
  local protected = { [1] = true, [n] = true }
  for index = n, math.max(1, n - keep_recent + 1), -1 do protected[index] = true end
  for index, msg in ipairs(messages) do
    if type(msg) == "table" and msg.pin == true then protected[index] = true end
  end
  local text = "〔窗口超限：摘要失败（" .. tostring(reason or "?") .. "），最早的若干条消息已自动省略，只保留任务原话与最近的消息。"
  if type(facts) == "string" and facts ~= "" then text = text .. "\n" .. facts end
  text = text .. "\n关键细节需要的话请重新查看/复述，或者重跑能安全重跑的命令。〕"
  local placeholder = message.user(text)
  local function build(keep)
    local kept, dropped = {}, 0
    kept[1] = placeholder
    for index = 1, n do
      if keep[index] then kept[#kept + 1] = messages[index] else dropped = dropped + 1 end
    end
    return kept, dropped
  end
  local keep = {}
  for index = 1, n do keep[index] = true end
  local kept, dropped = build(keep)

  -- 每条的 token 只算一次，之后丢组时从总数里减 —— 不再每丢一组就把整份历史重算一遍。
  --
  -- 以前这里（和发请求前的 L4）每次判 while 条件都调一次 estimate.total(kept)：一份
  -- 600 条、30 万 token 的历史要丢 200 多条消息，就是 100 多次整份重扫（每次还要
  -- 逐条回调 estimate.message）—— 实测 600 条 / 30 万 token 的一次兜底花了 18.4 秒、
  -- 34 MB 的字符串被反复数过（探针 h-lua-agent-loop-perf.lua）。而这条路的调用时机
  -- 恰恰是"窗口已经爆了、这一轮正等着发请求"，它该是毫秒级而不是十几秒。
  --
  -- 只有首次要 per[]；estimate.message 缺了（包换掉了估计器）就退回老写法，宁可变慢
  -- 也不能把"装不下"判错 —— 判错的后果是发一个必爆的请求。
  local per, sum
  if type(estimate.message) == "function" then
    per, sum = {}, 0
    for index = 1, n do
      local one = tonumber(estimate.message(messages[index])) or 0
      per[index] = one
      sum = sum + one
    end
  end
  -- 占位摘要本身也占 token：以前它藏在每轮 total(kept) 里被一起数，改成增量之后
  -- 必须显式加回来，否则"刚好差 20 token"的历史会被判成装得下、发出去照样 400。
  local placeholder_tokens = 0
  if per then
    placeholder_tokens = tonumber(estimate.message(placeholder)) or 0
  end
  local left = nil
  if per then left = sum + placeholder_tokens end
  local function kept_tokens()
    if left then return left end
    return estimate.total(kept)
  end

  -- 按"组"丢：带 tool_calls 的 assistant + 紧跟的 tool 结果是一个不可拆的单位。
  -- 以前逐条丢最早的消息：丢掉 assistant（tool_calls）却留下它的 tool 结果 → 请求体里
  -- 出现孤立的 role=tool（或 assistant 的调用没有对应结果）→ 网关直接
  -- HTTP 400 invalid_request_error（服务端 s1797667328 的 compact.fallback dropped=5
  -- 之后紧跟着 400，正是这种形状）。
  local function is_calls(msg)
    return type(msg) == "table" and msg.role == "assistant"
      and type(msg.tool_calls) == "table" and #msg.tool_calls > 0
  end
  local groups = {}
  do
    local index = 1
    while index <= n do
      local first = index
      if is_calls(messages[index]) then
        index = index + 1
        while index <= n and type(messages[index]) == "table" and messages[index].role == "tool" do
          index = index + 1
        end
      else
        index = index + 1
      end
      groups[#groups + 1] = { first = first, last = index - 1 }
    end
  end
  local function guarded(group)
    for index = group.first, group.last do
      if protected[index] then return true end
    end
    return false
  end
  local function drop_group(group)
    for index = group.first, group.last do
      if keep[index] then
        if left then left = left - (tonumber(per[index]) or 0) end
        keep[index] = false
      end
    end
  end
  -- `kept` / `dropped` 只在最后重建一次：增量路径下循环里没人读它们（`kept` 的唯一
  -- 用途是最后返回 / 写进 session，以及老写法下 estimate.total 要读的那份）。
  -- 丢组的循环里每轮都 build 一遍同样是白费 —— 一次兜底丢 200 组就是 200 次 O(n)。
  local function rebuild()
    if not per then kept, dropped = build(keep) end
  end

  -- 第一轮：只丢非保护段（整组丢）
  local guard = #groups
  while kept_tokens() > usable and guard > 0 do
    local victim = nil
    for _, group in ipairs(groups) do
      if keep[group.first] and not guarded(group) then victim = group; break end
    end
    if not victim then break end
    drop_group(victim)
    guard = guard - 1
    rebuild()
  end

  -- 第二轮（应急）：连保护段都装不下 → 只留占位 + 首组（含 1）+ 尾组（含 n）
  if kept_tokens() > usable then
    protected = { [1] = true, [n] = true }
    guard = #groups
    while kept_tokens() > usable and guard > 0 do
      local victim = nil
      for _, group in ipairs(groups) do
        if keep[group.first] and not guarded(group) then victim = group; break end
      end
      if not victim then break end
      drop_group(victim)
      guard = guard - 1
      rebuild()
    end
  end

  -- 最后的数是增量的那份（left），不再重扫一遍：它就是 kept 的和（占位 + 留下的各
  -- 条），而 kept 的内容正是由 keep[] 决定的。老写法（没有 per）才回落到 total。
  local after = kept_tokens()
  -- 增量路径下循环里没重建过 kept/dropped，这里补一次：调用方要拿到 kept 这份数组
  -- （写进 session.messages）和 dropped 这个计数（进事件给前端看"丢了几条"）。
  if per then kept, dropped = build(keep) end
  if after > usable then return nil, { dropped = dropped, tokens_after = after } end
  opts.session.messages = kept
  opts.ctx.session.messages = kept
  measured_set(opts.session.id, nil)
  return kept, { dropped = dropped, tokens_after = after, window = window, window_from = window_from }
end

-- 该压就压（阶梯）：
--   L0 预剪枝      窗口用到 tool_output.prune_at_percent%（默认 35%，v1 的三级阶梯恢复）就先剪旧
--                  tool 回显；剪完回到摘要线以下就跳过摘要（工具结果价值低、可回读，先剪最便宜）
--   L1 剪枝        到摘要线（tokens >= line = usable × compact_percent）先剪 tool 回显
--                  （保最近 keep_recent 条、保 spill 指针），不叫模型
--   L2 摘要        剪完仍到线 → 八段交接单；分块预算按窗口算（<= window*0.4），不超窗
--   L3 摘要失败    超窗类原因 → 素材再压一档重试一次；仍失败 → fit_messages 确定性兜底；
--                  同一回合在同一量级失败过就不再每步重试（避免疯狂摘要调用）
--   L4 发请求前    仍装不下窗口 → fit_messages 硬截断，保证不发必爆的请求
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

  local state = opts.compact_state
  if type(state) ~= "table" then
    state = {}
    opts.compact_state = state
  end

  -- token 数：DSH token-meter / Pi 的「usage 锚点 + 尾随增量」——
  -- 上一次 provider 报的真实 prompt token 为基线，只对锚点之后新增的消息按估算加增量。
  -- 没有有效锚点时退回 estimate.total。
  local guess = estimate.total(messages)
  local real = measured[opts.session.id]
  local measure = measure_of()
  local tokens
  if measure and type(measure.tokens) == "function" then
    tokens = measure.tokens(messages, estimate, real, measured_anchor[opts.session.id])
  else
    tokens = (type(real) == "number" and real > guess) and real or guess
  end

  -- 压缩预算：照 DSH compaction-basic（ResolvedCompactSpec）。
  --   messageBudget = window - reserve（本次请求的 max_output_tokens，夹窗口一半）
  --   threshold     = min(window × thresholdRatio, messageBudget - headroom)
  --                   ratio 取 compact_percent/100；headroom 默认 65,536
  --   retain        = messageBudget × retainRatio（默认 0.16）或显式 compact_keep_tokens
  -- 替代以前「usable = window - reserve - 5% margin、line = usable × percent」的三重
  -- 折扣；strategy 层的 percent 也由同一 spec 换算（percent = threshold / window），
  -- 两层不会再各算各的线。
  local spec = (measure and type(measure.spec) == "function") and measure.spec {
    window = window,
    reserve = tonumber(get("max_output_tokens")) or 0,
    ratio = (tonumber(get("compact_percent")) or 75) / 100,
  } or nil
  local usable, line, strategy_percent, retain_tokens
  if spec then
    usable, line, strategy_percent, retain_tokens = spec.usable, spec.threshold, spec.percent, spec.retain
  else
    -- compact.measure 没加载时的旧口径兜底（正常不会走）
    local reserve = math.min(tonumber(get("max_output_tokens")) or 0, math.floor(window / 2))
    local margin = math.max(4096, math.floor(window * 0.05))
    usable = window - reserve - margin
    if usable < 1024 then usable = window - reserve end
    if usable < 1024 then usable = window end
    local percent = tonumber(get("compact_percent")) or 75
    line = usable * math.min(percent, 95) / 100
    strategy_percent = (window > 0) and (percent * usable / window) or percent
    retain_tokens = tonumber(get("compact_keep_tokens"))
  end
  if line < 1 then line = 1 end
  if usable < 1 then usable = math.max(1, line) end

  -- 兜底截断的目标降到触发线以下再留 10% 滞回。
  local fit_target = math.floor(math.min(usable, line) * 0.9)
  if fit_target < 1024 then fit_target = math.min(1024, usable) end
  local function fit_now(list, reason, facts)
    local fitted, info = fit_messages(opts, list, estimate, fit_target, window, window_from, reason, facts)
    if not fitted then
      fitted, info = fit_messages(opts, list, estimate, usable, window, window_from, reason, facts)
    end
    return fitted, info
  end

  -- L0/L1 预剪枝（恢复 v1 的三级阶梯：窗口有余量不动；到预剪线先剪旧工具回显；
  -- 到摘要线才调用模型摘要）：工具结果价值低且可回读，先剪它常常能省掉一次摘要。
  -- 预剪线 = window × tool_output.prune_at_percent%（默认 35）；0 = 只在摘要线剪。
  local output = package.loaded["settings"] and get("tool_output") or nil
  local prune_enabled = not (type(output) == "table" and output.enabled == false)
  local prune_percent = tonumber(type(output) == "table" and output.prune_at_percent) or 35
  if prune_percent < 0 then prune_percent = 0 end
  if prune_percent > 95 then prune_percent = 95 end
  local prune_at = line
  if prune_percent > 0 then
    local pct_line = math.floor(window * prune_percent / 100)
    if pct_line < prune_at then prune_at = pct_line end
  end
  local prune = package.loaded["compact.prune"]
  if prune_enabled and tokens >= prune_at and type(prune) == "table" and type(prune.prune) == "function" then
    local head = tonumber(type(output) == "table" and output.head_chars) or 4000
    local tail = tonumber(type(output) == "table" and output.tail_chars) or 1000
    local keep_recent = tonumber(type(output) == "table" and output.keep_recent) or 8
    local pruned, report = prune.prune(messages, { head_chars = head, tail_chars = tail, keep_recent = keep_recent })
    if type(report) == "table" and (report.pruned or 0) > 0 then
      -- 剪枝也落盘（append-only 记录 + 加载时按锚折叠）：原始消息一条不删，
      -- 但重载/新进程看到的视图就是剪后的 —— 不再每次从头重剪一遍。
      local recorder = package.loaded["compact.record"]
      local session_mod = package.loaded["session"]
      if type(recorder) == "table" and type(recorder.prune_entry) == "function"
        and type(session_mod) == "table" and type(session_mod.append_prune) == "function" then
        local items = {}
        for index = 1, #messages do
          local before, after = messages[index], pruned[index]
          if type(before) == "table" and type(after) == "table" and after.pruned == true and after ~= before then
            items[#items + 1] = { anchor = recorder.anchor(before), ["from"] = #tostring(before.content), content = after.content }
          end
        end
        if #items > 0 then
          local entry = recorder.prune_entry(items, {
            tokens_before = estimate.total(messages), tokens_after = estimate.total(pruned),
          })
          if entry then
            local wrote, write_err = session_mod.append_prune(opts.session.id, entry)
            if not wrote then emit(opts, { ev = "prune.record_failed", reason = tostring(write_err) }) end
          end
        end
      end
      opts.session.messages = pruned
      opts.ctx.session.messages = pruned
      messages = pruned
      measured_set(opts.session.id, nil)
      tokens = estimate.total(pruned)
      emit(opts, { ev = "prune", pruned = report.pruned, saved_chars = report.saved,
        tokens = tokens, window = usable })
    end
  end
  if tokens < line then return false end

  -- 失败记忆：同一回合里同一量级失败过就不再重试摘要（不然每一步都烧一次模型调用）；
  -- 但发请求前的硬保证（L4）还是要做。
  if type(state.fail_tokens) == "number"
    and tokens <= state.fail_tokens + math.max(4096, math.floor(line * 0.05)) then
    if tokens > usable then
      local fitted, info = fit_now(messages, state.fail_reason or "摘要失败", nil)
      if fitted then
        emit(opts, { ev = "compact.dropped", dropped = info.dropped, tokens_before = tokens, tokens_after = info.tokens_after })
      end
    end
    return false
  end

  -- L2 摘要分块预算：固定 30,000 在长对话上会切出 8~20 块串行调用（每块几十秒到几分钟，
  -- 摘要本身就要等十几分钟，看起来像卡死/不回复）。按总 tokens 自适应放大到最多约 4 块，
  -- 单块仍不超过窗口 35%（给输出和指令留空间），上限/下限都保底。
  local chunk_tokens = tonumber(get("compact_chunk_tokens")) or 30000
  local adaptive = math.ceil(math.max(tonumber(tokens) or 0, 1) / 4)
  if chunk_tokens < adaptive then chunk_tokens = adaptive end
  local cap = math.floor(window * 0.35)
  if cap > 0 and chunk_tokens > cap then chunk_tokens = cap end
  if chunk_tokens < 800 then chunk_tokens = 800 end
  local summary_idle = math.max(tonumber(get("stream_idle_secs")) or 30, 120)
  local summary_timeout = math.max(tonumber(timeout_of(get)) or 300, 600)
  local function chars_for(budget) return math.max(800, math.min(4000, math.floor((budget - 600) * 2))) end

  -- 旧摘要 → 增量更新（在旧交接单上补）；没有就新建。这是避免"摘要套摘要"的关键。
  local apply = package.loaded["compact.apply"]
  local previous, version
  local first = messages[1]
  if type(apply) == "table" and type(apply.previous) == "function"
    and type(first) == "table" and first.role == "user" then
    local found, body = apply.previous(first.content)
    if found then previous, version = body, found end
  end

  local summary_max_tokens = math.min(tonumber(get("max_output_tokens")) or 16384, 16384)
  if summary_max_tokens < 1024 then summary_max_tokens = 1024 end

  local function attempt(budget)
    return strategy.run {
      messages = messages,
      tokens = tokens,
      window = window,
      percent = strategy_percent,
      keep_tokens = retain_tokens,
      chunk_tokens = budget,
      message_chars = chars_for(budget),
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
          base_url = r.base_url or (((r.provider == "legacy" or r.provider == "") and get("base_url")) or nil),
          key = r.key or (((r.provider == "legacy" or r.provider == "") and get("api_key")) or nil),
          -- 八段交接单几千 token 就够：独立 16384 + low 思考，避免 131k/302k 输出上限把摘要拖慢或撑超限。
          max_tokens = summary_max_tokens,
          reasoning_effort = "low",
          timeout = summary_timeout, idle_timeout = summary_idle,
          proxy = get("proxy"),
        }
      end,
    }
  end

  local out, report = attempt(chunk_tokens)
  if type(out) ~= "table" then
    local reason = tostring(report or "")
    local lower = reason:lower()
    local sizeish = lower:find("context", 1, true) or lower:find("too large", 1, true)
      or lower:find("too long", 1, true) or lower:find("length", 1, true)
      or lower:find("token", 1, true) or lower:find("413", 1, true) or lower:find("400", 1, true)
      or lower:find("exceed", 1, true) or lower:find("超过", 1, true) or lower:find("超窗", 1, true)
    if sizeish then
      -- L3a 超窗类失败：把素材再压一档（分块与每条消息长度减半 = 截断一部分内容）重试一次
      local smaller = math.max(800, math.floor(chunk_tokens / 2))
      out, report = attempt(smaller)
    end
    if type(out) ~= "table" then
      -- L3b 确定性兜底：不叫模型，截断最早消息 + 占位摘要（保住任务原话 / 最近 / pinned / 事实栏）
      local summary_mod = package.loaded["compact.summary"]
      local facts = nil
      if type(summary_mod) == "table" and type(summary_mod.facts_of) == "function" then
        local okf, got = pcall(summary_mod.facts_of, messages)
        if okf and type(got) == "string" then facts = got end
      end
      local fitted, info = fit_now(messages, report or "摘要失败", facts)
      state.fail_tokens, state.fail_reason = tokens, tostring(report or "")
      if fitted then
        emit(opts, { ev = "compact.fallback", reason = tostring(report or ""), dropped = info.dropped,
          tokens_before = tokens, tokens_after = info.tokens_after, window = window, window_from = window_from })
      else
        emit(opts, { ev = "compact.skipped", reason = tostring(report or ""), tokens = tokens,
          window = window, window_from = window_from })
      end
      return false
    end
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
  measured_set(opts.session.id, nil)
  emit(opts, {
    ev = "compact", from = #messages, to = #out,
    version = report and report.version or nil,
    summarized = report and report.summarized or nil,
    pinned = report and report.pinned or nil,
    tokens_before = report and report.tokens_before or tokens,
    tokens_after = report and report.tokens_after or nil,
  })

  -- L4 发请求前的硬保证：摘要完了仍装不下窗口 → 硬截断到装得下（永远不发必爆的请求）
  local after = estimate.total(out)
  if after > usable then
    local fitted, info = fit_messages(opts, out, estimate, usable, window, window_from, "摘要后仍超窗", nil)
    if fitted then
      emit(opts, { ev = "compact.dropped", dropped = info.dropped, tokens_before = after, tokens_after = info.tokens_after })
    end
  end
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
    -- 对话中途换包：调用方把这个回调传进来（cli.main 的 handle_prompt 传的是
    -- tools_for）。以前这里**漏了转发**，branch 里的 opts.refresh 永远是 nil，
    -- "换包后重建工具表"只是看起来存在 —— 停用/启用包在模型眼里根本不生效。
    refresh = args.refresh,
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
    -- 界面提交的"停用/启用包、改设置"本来只由 serve/window 主循环取；一个长回合正
    -- 跑着时那条循环被 handle_prompt 占着，用户点了"停用"就要等到回合结束才生效，
    -- 而界面 700ms 后回读的还是旧快照 —— 看起来就是"包停不掉"（勾自动弹回来）。
    -- 每一步开头（两次请求之间）代取一次：此刻重建工具表最安全。
    local main_mod = package.loaded["cli.main"]
    if type(main_mod) == "table" then
      if type(main_mod.drain_settings) == "function" then pcall(main_mod.drain_settings, 0) end
      if type(main_mod.drain_packs) == "function" then pcall(main_mod.drain_packs, 0) end
    end
    -- 包集合变了就在这一步开头重算工具表和提示词：这正是"对话中途换包"的生效点。
    -- 放在请求之间而不是打断正在飞的请求和正在跑的工具 —— 那些在这一步里跑完，
    -- 而下一步是一次新请求，模型看到的是新的工具表。
    if type(packs) == "table" and type(packs.generation) == "function" then
      local now = packs.generation()
      if generation ~= nil and now ~= generation then
        generation = now
        if type(opts.refresh) == "function" then
          -- 回调返回新的工具表（tools_for 的返回值）就换上：只调 refresh 却继续问
          -- 旧的 opts.tools 要工具，等于换了表又用旧表。
          local okr, fresh = pcall(opts.refresh)
          if okr and type(fresh) == "table" and type(fresh.schemas) == "function" then
            opts.tools = fresh
          elseif type(package.loaded["tools"]) == "table" then
            opts.tools = package.loaded["tools"]
          end
        end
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
    -- 后台作业/子代理完成自动回传（回合内）：模型本来要收尾时，把已结算的 notify
    -- 作业合成一条用户消息塞回去继续下一步（不用人再敲"继续"）。
    -- 消费即 ack（jobs.consume 写 .notified）：每个作业只回传一次；循环本身没有
    -- max_steps（契约），所以靠 ack 保证有限，别在这里再加计数。
    if not again and not stop then
      local jobsmod = package.loaded["tools.jobs"]
      if type(jobsmod) == "table" and type(jobsmod.consume) == "function" then
        local okc, note = pcall(jobsmod.consume, { session = session.id })
        if okc and type(note) == "string" and note ~= "" then
          append(opts, opts.message.user("【后台作业完成】\n" .. note))
          again = true
        end
      end
    end
    -- 自动继续（包的钩子）：模型本来没工具可调要收尾了，dispatch "turn.continue"
    -- 可以拦住它 —— 返回一段文字 → 当用户消息塞回去继续下一步（长任务/目标没做完）；
    -- 返回 { renew = true, reason = "…" } → 让调用方（cli.run）在同一会话上再开一回合
    -- （outcome.renewed 终于有人置了：以前 agent.renew 没人调用，cli.run 的续轮分支是死的）。
    if not again and not stop then
      local dispatch = package.loaded["dispatch"]
      if type(dispatch) == "table" and type(dispatch.has) == "function"
        and type(dispatch.call) == "function" and dispatch.has("turn.continue") then
        local okh, more = pcall(dispatch.call, "turn.continue", {
          session = session, outcome = opts.outcome, session_id = session.id,
        })
        if okh and type(more) == "string" and more:match("%S") then
          append(opts, opts.message.user(more))
          again = true
        elseif okh and type(more) == "table" then
          if more.renew == true then
            opts.outcome.renewed = true
            opts.outcome.renew_reason = tostring(more.reason or "turn.continue")
          elseif type(more.text) == "string" and more.text:match("%S") then
            append(opts, opts.message.user(more.text))
            again = true
          end
        end
      end
    end
  end

  emit(opts, { ev = "turn.end", steps = opts.outcome.steps,
    tool_calls = opts.outcome.tool_calls })
  opts.outcome.stop = stop
  return opts.outcome
end

return M
