-- 模型窗口多大，以及这个数字是谁说的。
--
-- # 为什么实测到的数压过表
--
-- 表里的数字是照厂商文档手抄的保守估计，而同一个模型 id 在不同网关上的窗口并不
-- 一样（同一条 `gemini-3-*` 在自建路由上可能只卖 8192）。provider 报错时点名的
-- 那个上限是"这台机器上"的事实，所以 `set` 记下来的数永远先于表。

local M = {}

-- 猜低不猜高：猜高了是一整轮对话在厂商那边报错，猜低了只是提早压缩一次。
-- 读一个设置；没有 settings 模块或读不到就用调用方给的默认值。
---
--- 这些阈值以前是模块里的常量。做成设置是因为它们全都"因机器而异"：
--- 模型换了 tokenizer 就变了、窗口大小不一样保留预算也不该一样。
local function setting(key, fallback)
  local store = package.loaded["settings"]
  if type(store) == "table" and type(store.read) == "function" then
    local ok, value = pcall(store.read, key)
    if ok and value ~= nil then return value end
  end
  return fallback
end
local ASSUMED = 32768

-- provider 报的数落在外面就不收。比这小的多半是请求里的 token 数、状态码或者
-- 消息 id；比这大的多半是字节数或账单，存进去等于把压缩关掉。
local MIN_PLAUSIBLE, MAX_PLAUSIBLE = 1000, 10000000

-- 手抄自各家文档，同族有多档时取最小的一档；数字不是 provider 报的。
local KNOWN = {
  { "gemini-3", 1000000 }, { "gemini-2", 1000000 }, { "gemini-1", 1000000 },
  { "claude", 200000 }, { "kimi", 256000 }, { "minimax", 200000 },
  { "moonshot", 128000 }, { "deepseek", 128000 }, { "qwen", 128000 },
  { "glm", 128000 }, { "mimo", 128000 }, { "llama", 128000 },
  { "mistral", 128000 }, { "gpt-4", 128000 }, { "gpt-5", 128000 },
  { "gpt-6", 128000 }, { "o1", 128000 }, { "o3", 128000 }, { "o4", 128000 },
}

-- 进程内共享一张表：学到数的是循环，要用数的是下一次压缩判定，两者不持有对方。
local reported = {}

--- 去掉首尾空白。表里的键和查表用的键必须是同一个，带空格的 id 会变成两条记录。
local function trim(text)
  return (text:match("^%s*(.-)%s*$"))
end

--- `pattern` 是否作为整词出现（两端是 id 的头尾或非字母数字）。
---
--- 不能用裸 `find`：那样 `mimo` 会认领 `mimosa-7b`、`o1` 会认领任何带这两个字符
--- 的 id，每次都是往大里猜，正是这张表要避免的方向。
local function token_at(id, pattern)
  local from = 1
  while true do
    local start, stop = id:find(pattern, from, true)
    if not start then return false end
    local clean_start = start == 1 or not id:sub(start - 1, start - 1):match("%w")
    local clean_stop = stop == #id or not id:sub(stop + 1, stop + 1):match("%w")
    if clean_start and clean_stop then return true end
    from = stop + 1
  end
end

--- 查表，最长命中的那个说了算（`gemini-3` 要压过假想的 `gemini`）。
local function from_table(id)
  local tokens, longest = nil, 0
  for _, row in ipairs(KNOWN) do
    if #row[1] > longest and token_at(id, row[1]) then
      tokens, longest = row[2], #row[1]
    end
  end
  return tokens
end

--- 这个模型的上下文窗口（prompt + 输出）。
---
--- 永远返回一个数：调用方是压缩判定，一问一答的路上不该出现"查不到"。
--- 第二个返回值是"这个数是谁说的"：reported（provider 实测）/ table（手抄模型表）/
--- assumed（未知模型按 fallback_context_window 假设）。注意：settings.context_window
--- 才是压缩判定里最高的优先级；这里只是没写设置时的兜底。
function M.of(model)
  local id = type(model) == "string" and trim(model:lower()) or ""
  local assumed = tonumber(setting("fallback_context_window", ASSUMED)) or ASSUMED
  if id == "" then return assumed, "assumed" end
  local got = reported[id]
  if got then return got, "reported" end
  got = from_table(id)
  if got then return got, "table" end
  return assumed, "assumed"
end

--- 记住 provider 实测出来的窗口。
---
--- 不是静默丢弃：报的数不合理时调用方得能记下来是谁说了什么，否则"压缩为什么
--- 一直不触发"就变成没有线索的问题。
function M.set(model, tokens)
  local id = type(model) == "string" and trim(model) or ""
  if id == "" then
    return nil, "window.set: 模型 id 必须是非空字符串"
  end
  if type(tokens) ~= "number" or tokens % 1 ~= 0 then
    return nil, ("window.set: %q 的窗口必须是整数，收到 %s"):format(id, tostring(tokens))
  end
  if tokens < MIN_PLAUSIBLE or tokens > MAX_PLAUSIBLE then
    return nil, ("window.set: %q 报的 %d 不像窗口（应在 %d..%d），没记住")
      :format(id, tokens, MIN_PLAUSIBLE, MAX_PLAUSIBLE)
  end
  reported[id:lower()] = tokens
  return true
end

return M
