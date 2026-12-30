-- 历史占多少 token，以及每条消息各占多少。
--
-- # 估算器来源：照抄 DeepSeek Harness（DSH）的 token-meter 结构，
-- # 但文本计价按实测口径修正（DSH 的 /4 对中文低估约 3~4 倍）
--
--   @deepseek-ai/dsh-token-meter/src/estimate.ts （MIT，deepseek-ai/deepseek-harness）
--   · CHARS_PER_TOKEN = 4：ASCII 按 4 字符 / 1 token
--   · WIDE_PER_TOKEN = 1：非 ASCII 字符（中文等）按 1 字符 / 1 token。DSH 的 /4
--     对中文只有 0.25 token/字（它自己靠 provider usage 基线兜底）；我们这里只有
--     max(real, guess)，不够，所以中文按 1 字 1 token（同时不再按 UTF-8 字节数 ×3）
--   · BLOCK_OVERHEAD = 4：每个内容块的结构开销
--   · ROLE_OVERHEAD = 4：每条消息的角色开销
--   · tool-call 块：name/arguments 按上面文本口径 + BLOCK_OVERHEAD
--   · 其它块：BLOCK_OVERHEAD + JSON 编码文本按上面口径
--   · system 消息：各块文本 trim 后按文本口径求和（块间 2 字符），+ ROLE_OVERHEAD；
--     空 system = 0；不逐块加 BLOCK_OVERHEAD
--
-- DSH 的 token-meter 把 provider 真实 usage 当基线（baseline kind=usage + surface delta）。
-- 我们内核 loop 里本来就有实测 usage（measured[id] = turn.usage.input）与估算取大，
-- 所以照抄这条启发式即可；旧版把 UTF-8 宽字节（一个汉字 3 字节）直接算成 token，
-- 中文会被高估约 3 倍（实测一次会话 681,176 估算 vs 约 32 万合理粗估），这里改成按字符。
--
-- # 与 DSH 的一处差异：reasoning
--
-- DSH 的 reasoning 是 content 数组里的一个块，所以 estimateContent 会给它计价。
-- 我们的 msg.reasoning 是独立字段，且 llm/wire.lua 的 assistant() 只把 content 和
-- tool_calls 发回去、不发 reasoning —— 因此这里不算 msg.reasoning，保持和真实请求一致。
-- 图片仍沿用旧口径：每张 800 token（msg.images）。
--
-- # 兼容
--   接口不变：M.text / M.message / M.each / M.total
--   设置键不变：estimate_ascii_per_token（默认 4）、estimate_per_message（默认 4）

local M = {}

-- 读一个设置；没有 settings 模块或读不到就用调用方给的默认值。
local function setting(key, fallback)
  local store = package.loaded["settings"]
  if type(store) == "table" and type(store.read) == "function" then
    local ok, value = pcall(store.read, key)
    if ok and value ~= nil then return value end
  end
  return fallback
end

local CHARS_PER_TOKEN = 4
local WIDE_PER_TOKEN = 1
local BLOCK_OVERHEAD = 4
local ROLE_OVERHEAD = 4
local IMAGE_TOKENS = 800

local function per_token()
  local n = tonumber(setting("estimate_ascii_per_token", CHARS_PER_TOKEN)) or CHARS_PER_TOKEN
  if n <= 0 then n = CHARS_PER_TOKEN end
  return n
end

-- 文本 → token：ASCII 每 per_token 字符 1 token；非 ASCII 字符（中文等）WIDE_PER_TOKEN 字 1 token。
-- 纯 ASCII 走无 pattern 的快路；混合文本按连续宽字节段数出宽字符数（utf8.len 取字符，不按字节）。
local function tokens_of(text)
  if type(text) ~= "string" or text == "" then return 0 end
  local per = per_token()
  if utf8.len(text) == #text then
    return math.ceil(#text / per)
  end
  local wide_bytes, wide_chars = 0, 0
  for run in text:gmatch("[^\0-\127]+") do
    wide_bytes = wide_bytes + #run
    wide_chars = wide_chars + (utf8.len(run) or #run)
  end
  local ascii = #text - wide_bytes
  return math.ceil(ascii / per) + math.ceil(wide_chars * WIDE_PER_TOKEN)
end

--- 一段文本大概几个 token（ASCII ÷4，中文等非 ASCII 1 字 1 token）。
function M.text(text)
  return tokens_of(text)
end

-- 结构块（非 text / reasoning）：按 JSON 编码字符数计价。宿主没 host.json_encode 时兜底 tostring。
local function json_text(value)
  if host and type(host.json_encode) == "function" then
    local ok, encoded = pcall(host.json_encode, value)
    if ok and type(encoded) == "string" then return encoded end
  end
  return tostring(value)
end

-- content 可能是字符串，也可能是块数组（string 或 {type=..., text=..., ...}）。
local function as_blocks(content)
  if type(content) == "string" then
    if content == "" then return {} end
    return { { type = "text", text = content } }
  end
  if type(content) ~= "table" then return {} end
  return content
end

--- 一条消息大概几个 token。
---
--- 照 DSH 的 estimateMessage / estimateSystemMessage：
---   · 非 system：ROLE_OVERHEAD + Σ(块价) + tool_calls 价 + 图片价
---   · system：文本 trim 字符求和（块间 +2）后 ceil(/4) + ROLE_OVERHEAD（空 -> 0）
function M.message(msg)
  if type(msg) ~= "table" then return 0 end
  local role_overhead = tonumber(setting("estimate_per_message", ROLE_OVERHEAD))
  if not role_overhead or role_overhead < 0 then role_overhead = ROLE_OVERHEAD end
  local blocks = as_blocks(msg.content)

  if msg.role == "system" then
    local tokens = 0
    for _, block in ipairs(blocks) do
      local text
      if type(block) == "string" then
        text = block
      elseif type(block) == "table" and block.type == "text" then
        text = type(block.text) == "string" and block.text or ""
      elseif type(block) == "table" then
        text = json_text(block)
      else
        text = ""
      end
      local trimmed = type(text) == "string" and text:match("^%s*(.-)%s*$") or ""
      if trimmed ~= "" then
        if tokens > 0 then tokens = tokens + math.ceil(2 / per_token()) end
        tokens = tokens + tokens_of(trimmed)
      end
    end
    if tokens == 0 then return 0 end
    return tokens + role_overhead
  end

  local tokens = role_overhead
  for _, block in ipairs(blocks) do
    if type(block) == "string" then
      if block ~= "" then
        tokens = tokens + tokens_of(block) + BLOCK_OVERHEAD
      end
    elseif type(block) == "table" then
      local kind = block.type
      if kind == "text" or kind == "reasoning" then
        local text = type(block.text) == "string" and block.text or ""
        if text ~= "" then
          tokens = tokens + tokens_of(text) + BLOCK_OVERHEAD
        end
      else
        tokens = tokens + BLOCK_OVERHEAD + tokens_of(json_text(block))
      end
    end
  end

  -- tool_calls（内部形状 {name, arguments}；也认 OpenAI 的 {function={name,arguments}}）
  if type(msg.tool_calls) == "table" then
    for _, call in ipairs(msg.tool_calls) do
      if type(call) == "table" then
        local fn = type(call["function"]) == "table" and call["function"] or call
        tokens = tokens + tokens_of(fn.name) + tokens_of(fn.arguments) + BLOCK_OVERHEAD
      end
    end
  end

  if type(msg.images) == "table" and #msg.images > 0 then
    tokens = tokens + #msg.images * IMAGE_TOKENS
  end

  return tokens
end

--- 每条消息各占多少 token（和 `messages` 同下标的数组）。
function M.each(messages)
  local out = {}
  for index, msg in ipairs(type(messages) == "table" and messages or {}) do
    out[index] = M.message(msg)
  end
  return out
end

--- 整段历史大概多少 token。
function M.total(messages)
  local sum = 0
  for _, one in ipairs(M.each(messages)) do sum = sum + one end
  return sum
end

return M
