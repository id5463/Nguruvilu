-- 模型通信的门面：谁在跟模型说话，由这里决定。
--
-- # 为什么要有这一层
--
-- 上层（agent.loop）不该知道请求是发到 OpenAI 还是 Anthropic 的形状——它只知道
-- "发一段历史，收回文本和工具调用"。协议实现在 `llm/api/*`，按 `model.api` 选。
--
-- 兄弟模块从 `opts.deps` 或 `package.loaded` 取：包换掉一个 api 实现之后，
-- 下一次请求就该走新的那一份，`require` 会把它绑死在旧的上面。

local M = {}

local function dep(name)
  return package.loaded["llm." .. name] or package.loaded[name]
end

local APIs = {
  ["openai-completions"] = "llm.api.openai-completions",
  ["openai-responses"] = "llm.api.openai-responses",
  ["anthropic-messages"] = "llm.api.anthropic-messages",
  ["google-generative"] = "llm.api.google-generative",
}

-- 同一张形状各家写法不同，设置里写的是人话。`llm.provider` 有一张同样的表
-- ("设置里可能写 claude")，但那边是给"选实现/挑鉴权头"用的；这里要对上的是
-- `llm.stream{ api = r.api }` / `api_name = 设置里抄来的字符串` 这条最自然的调用，
-- 所以门面自己也得认别名 —— 否则设置写 "Claude" 得到的是"不认识的 api"，而
-- `provider.of` 那边明明认得。
--
-- 表必须和 `provider.lua` 的 ALIAS 保持一致（同一条规矩不写在两处）；这里只收
-- 形状名和最常见的别名，别把 `azure` 引进来：Azure 是"厂商变体"（鉴权头不同），
-- 该由 `provider.of` 挑，门面这里没有那张表。
local ALIAS = {
  openai = "openai-completions", chat = "openai-completions",
  ["chat-completions"] = "openai-completions", completions = "openai-completions",
  anthropic = "anthropic-messages", claude = "anthropic-messages",
  messages = "anthropic-messages",
  responses = "openai-responses",
  gemini = "google-generative", google = "google-generative",
  generativelanguage = "google-generative",
}

-- 名字来自配置、命令行和包：大小写与首尾空白不该决定认不认得
-- （`llm.providers.get` 的注释里就写着这条）。
local function normalize(name)
  if type(name) ~= "string" then return nil end
  local one = name:match("^%s*(.-)%s*$")
  if one == nil or one == "" then return nil end
  one = one:lower()
  return ALIAS[one] or one
end

--- 一个模型该走哪个实现。
---
--- `api` 字段是权威：同一个 provider 可以有两种实现（Azure 就是），
--- 所以不能靠 provider 名字猜。
function M.api_of(model, opts)
  -- 两种形状都收：`{ api = "anthropic-messages" }`（表）和裸串 `"anthropic-messages"`。
  --
  -- 裸串必须在这里认：设置里的 `api` 就是字符串（`settings.route` 的返回值、`provider.of`
  -- 的 `api` 字段都是），调用方照着它写 `llm.stream{ api = r.api, … }` 是最自然的一种。
  -- 上一版只读 `model.api`，而字符串上取 `.api` 是 nil —— 于是**静默**落到默认的
  -- `openai-completions`：Anthropic/Gemini/Responses 的请求被按 Chat Completions 的
  -- 形状发出去（实测四种串全部 dispatch 到 openai-completions）。不报错是最坏的一种错。
  local name = type(model) == "string" and model or (model and model.api)
  name = normalize(name)
  if name == nil then
    -- 没写 `api` 的模型按 OpenAI 兼容处理：这是绝大多数网关的形状。
    name = "openai-completions"
  end
  local module_name = APIs[name]
  if module_name == nil then
    -- 支持哪几种要列出来：这里以前只传了一个值给两个 %s/%q 的 format，
    -- 报出来的是 "bad argument #2 to 'format' (no value)" —— 用户看到的不是
    -- "api 名字写错了"，而是内核自己崩了一句。名字写错是最常见的一种错。
    local names = {}
    for id in pairs(APIs) do names[#names + 1] = id end
    table.sort(names)
    error(("llm: 不认识的 api %q（支持：%s）")
      :format(tostring(name), table.concat(names, ", ")), 0)
  end
  if opts and type(opts.deps) == "table" and opts.deps[name] then
    return opts.deps[name]
  end
  local ok, module = pcall(require, module_name)
  if not ok then
    error(("llm: 加载 %q 失败：%s"):format(module_name, tostring(module)), 0)
  end
  return module
end

--- 发一次请求，事件逐条交给 `on_event`。
---
--- 返回 `{text, tool_calls, usage, stop}`：这是上层唯一认的形状。
-- 时间注入：只改发往模型请求里的消息副本，不写进会话历史（避免污染存档和界面），
-- 且只附在最后一条 user 消息尾部，保留系统提示与更早历史的 prompt cache 前缀。
-- 精度到分钟：同一分钟内的多次工具往返不会反复刷新前缀缓存。
-- inject_time=false 时完全跳过内核自动注入的 [当前时间]；时间改由 time 包按需查询。
local function time_injection_enabled()
  local store = package.loaded["settings"]
  if type(store) == "table" and type(store.read) == "function" then
    local ok, value = pcall(store.read, "inject_time")
    if ok and value ~= nil then return value ~= false and value ~= "false" end
  end
  return true
end

local function with_time_tail(list)
  if not time_injection_enabled() then return list end
  if type(list) ~= "table" then return list end
  local last_u = nil
  for i = #list, 1, -1 do
    local m = list[i]
    if type(m) == "table" and m.role == "user" then
      last_u = i
      break
    end
  end
  if not last_u then return list end
  local now = os.time()
  -- 莫斯科全年固定 UTC+3（无夏令时）；用 os.date("!", ...) 以 UTC 格式化避免本机时区影响
  local msk = os.date("!%Y-%m-%d %H:%M", now + 3 * 3600)
  -- 本机时间不带 `%Z`：C 库的 `strftime("%Z")` 在中文 Windows 上给的是 GBK 字节
  -- （「中国标准时间」），`utf8.len` 为 nil —— 不是合法 UTF-8，进 `host.json_encode`
  -- 直接抛 `invalid type: byte array`，于是一个请求都发不出去（实测 2026-12-30 起
  -- 从仓库 err 目录跑的全挂）。时区偏移自己算：本地钟 - UTC 钟（按分钟，+05:30
  -- 这类半小时区也要算对），用 `+08` / `+05:30` 这种写法，既是合法 UTF-8 又不依赖平台 `%Z`。
  local offset_minutes = math.floor((now - os.time(os.date("!*t", now))) / 60 + 0.5)
  local zone
  if offset_minutes == 0 then
    zone = "UTC"
  else
    local sign = offset_minutes > 0 and "+" or "-"
    local abs_min = math.abs(offset_minutes)
    local hh, mm = math.floor(abs_min / 60), abs_min % 60
    zone = ("UTC%s%02d"):format(sign, hh) .. (mm ~= 0 and (":%02d"):format(mm) or "")
  end
  local srv = os.date("%Y-%m-%d %H:%M", now) .. " (" .. zone .. ")"
  local stamp = ("\n\n[当前时间] 莫斯科时间 %s (UTC+3, MSK)；本机时间 %s"):format(msk, srv)

  local out = {}
  for i = 1, #list do out[i] = list[i] end
  local m = list[last_u]
  local copy = {}
  for k, v in pairs(m) do copy[k] = v end
  if type(m.content) == "string" then
    copy.content = m.content .. stamp
  elseif type(m.content) == "table" then
    local parts = {}
    for i = 1, #m.content do parts[i] = m.content[i] end
    parts[#parts + 1] = { type = "text", text = stamp }
    copy.content = parts
  else
    copy.content = stamp:gsub("^%s+", "")
  end
  out[last_u] = copy
  return out
end

function M.stream(opts)
  if type(opts) ~= "table" then
    error("llm.stream: 需要一张表", 2)
  end
  local model = opts.model
  if type(model) ~= "string" or model == "" then
    error("llm.stream: 缺 model", 2)
  end

  local deps = opts.deps or {}
  deps.sse = deps.sse or dep("sse")
  deps.toolcalls = deps.toolcalls or dep("toolcalls")
  deps.wire = deps.wire or dep("wire")

  local api = M.api_of(opts.api or { api = opts.api_name }, { deps = deps })
  -- 整张 opts 浅拷贝过去，而不是手写白名单。
  --
  -- 之前这里是显式 11 个字段的 request 表，把 loop 从设置读出来并传下来的
  -- max_tokens（max_output_tokens）、reasoning_effort、extra_body 全漏掉了：
  -- 上层传了、设置里也写了，api 实现（anthropic / google / wire）里也都写了对应的
  -- 字段逻辑，但到他们手里 opts.max_tokens 永远是 nil —— 设置对请求体等于没生效
  -- （"reasoning_effort 一直没发出去"、"max_tokens 发不出去"那两条就是这么来的）。
  -- 白名单每加一个请求字段就得改一次，漏一次就静默失效；改成透传，协议实现各取所需。
  local request = {}
  for key, value in pairs(opts) do request[key] = value end
  request.model = model
  request.deps = deps
  request.on_event = opts.on_event
  request.messages = with_time_tail(opts.messages)
  local summary, err = api.stream(request)
  if summary == nil then
    return nil, M.explain(err, opts.key)
  end
  return summary
end

-- 各家 4xx/5xx 的错误体形状不同，但"人话"这一层是共通的：宿主 `host.net.stream`
-- 回的是 `HTTP 429: {"error":{"message":"…","type":"rate_limit_error"}}` 这样的
-- 一整块 JSON，原样丢给上层的结果是界面上一条 200 字的 JSON 串，而真正该看见的
-- 只有那句 message。
--
-- 为什么放在这个门面上而不是各协议里：四种协议的错误体是宿主统一截下来的
-- （`stream.rs` 的 `HTTP {status}: {text}`），解析规则只需要一份。
--
-- 只摘 message/type/code 这几个字段，**不碰原文里的其他内容**：key 不该出现在
-- 任何日志/交付里，而错误体里偶发的长串（base64、令牌）到这里一律截半。
local function strip(text, limit)
  local one = tostring(text or ""):gsub("%s+", " "):match("^%s*(.-)%s*$") or ""
  if #one > (limit or 300) then one = one:sub(1, limit or 300) .. "…" end
  return one
end

-- 有的端点会在 401 里把收到的 key 回显一遍（"invalid api key: sk-…"）。错误会进
-- 日志、进界面、进交付记录，所以这里把真值抹掉再往外走：**只有长度和来源**该被
-- 记住，真值永远不该出现在任何一条日志里（凭据只住 credentials.json）。
local function redact(text, key)
  if type(key) ~= "string" or #key < 6 then return text end
  local out, from = text, 1
  while true do
    local at, last = text:find(key, from, true)
    if not at then break end
    out = out:sub(1, at - 1) .. "<key>" .. out:sub(last + 1)
    from = last + 1
  end
  return out
end

function M.explain(err, key)
  local text = tostring(err or "")
  -- 形态：`前缀: HTTP <状态码>: <体>`（协议实现会保留自己的前缀，比如
  -- "openai-completions: HTTP 429: {...}"）。
  local body_text = text:match("HTTP%s*%d+:?%s*(.+)$")
  if not body_text then
    return strip(redact(text, key), 300)
  end
  local ok, doc = pcall(host.json_decode, body_text)
  local message
  if ok and type(doc) == "table" then
    local box = doc.error
    if type(box) == "table" then
      message = box.message or box.msg
      -- 有的网关把说明放在 `error` 的字符串里（DeepSeek 的部分端点）。
      if message == nil and type(box.error) == "table" then message = box.error.message end
      if message == nil and type(box.error) == "string" then message = box.error end
    elseif type(box) == "string" then
      message = box
    end
    message = message or doc.message or doc.detail or doc.msg
  end
  if message == nil or message == "" then
    -- 解不成 JSON（HTML 错误页、纯文本）：至少别把整页贴进界面。
    return strip(redact(text, key), 300)
  end
  -- 保留"哪一步、什么状态码"：只报 message 的话，401 和 429 看起来一样。
  local head = text:match("^(.-)HTTP%s*%d+") or ""
  local code = text:match("HTTP%s*(%d%d%d)")
  return strip(redact(("%sHTTP %s：%s"):format(head, tostring(code or "?"), tostring(message)), key), 300)
end

return M
