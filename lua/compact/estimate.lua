-- 历史占多少 token，以及每条消息各占多少。
--
-- # 为什么不是"字符数除以 4"就完
--
-- 早先的估算只有一句 `#chars / 4`，它把三件不同的事算成了同一个数：
-- ① 一条 5 MB 的 bash 回显；② 一条"好"；③ 一条只有 tool_calls、正文为空的
-- assistant。压缩要按 token 决定"从哪切"，而切点的质量完全取决于这个估算能不能
-- 分清这三者。所以这里给到**每条消息**，不只是总数。
--
-- # 为什么不引分词器
--
-- 内核只依赖 `host.*`，而一个真正的分词器要么几百 KB 的表、要么一次远程调用。
-- 压缩本来就是粗略动作：宁可估高一点早点压，不要估低等到厂商回 400。
-- 估高的代价是多花一次摘要的钱；估低是整个回合发不出去。
--
-- # 中文为什么按 1 字 ≈ 1 token
--
-- UTF-8 下一个汉字 3 字节，主流分词器对中文大约 1 字 1~1.5 token；对 ASCII
-- 大约 4 字符 1 token。按字节统除会严重低估中文，所以分成两堆分别算。

local M = {}

-- ASCII 4 字符 1 token，非 ASCII 1 字符 1 token。这两个数只影响"什么时候压"，
-- 不影响正确性；改它们之前先想清楚是不是在掩盖别的问题。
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
local ASCII_PER_TOKEN = 4

-- 每条消息的固定开销：role、分隔符、id 这些都会进请求。
local PER_MESSAGE = 4

local function text_of(content)
  if type(content) == "string" then return content end
  if type(content) ~= "table" then return "" end
  local parts = {}
  for _, part in ipairs(content) do
    if type(part) == "string" then
      parts[#parts + 1] = part
    elseif type(part) == "table" and type(part.text) == "string" then
      parts[#parts + 1] = part.text
    end
  end
  return table.concat(parts, "\n")
end

--- 一段文本大概几个 token。
---
--- # 为什么不再逐字节数 ASCII
---
--- 以前这里是 `for byte in text:gmatch("[%z\1-\127]") do ascii = ascii + 1 end`：
--- 在 Lua 层每字节一次迭代 + 每次分配一个单字符串，实测 8 MB 要 2.8~6.8 s（≈1 MB/s）。
--- 而 `estimate.total` 每轮对话都被问好多次（发请求前、判定该不该压、摘要前后对账），
--- 一条 8 MB 的 bash 回显就把一次估算拖到秒级，"什么时候压"这件事本身成了每轮必付的税。
--- 现在分两条路，都在 C 层跑：
--- ① 纯 ASCII（`utf8.len(text) == #text`，C 层扫一遍即可判定，8 MB 约 0.1 s）：直接
---    `math.ceil(#text / per_token)`，根本不用数——所有字节都是 ASCII，`#text` 就是个数；
--- ② 含非 ASCII／非法 UTF-8（`utf8.len` 回 nil）：用 `gmatch("[^\0-\127]+")` 按"连续宽
---    字节段"数出宽字节字节数，再从 `#text` 里减。比起数 ASCII 字节，扫的是**段**而不是
---    每个字节，段落越密越省（混合中文 8 MB 从 3.4 s 降到 1.6 s）；比 `gsub("[^\0-\127]","")`
---    省掉那份几 MB 的临时结果串（内存峰值）。
---
--- 两条路都必须与旧实现**逐位等价**（`wide = #text - ascii` 数的是字节不是字符，中文
--- 一个汉字算 3，这是既有语义，不要顺手"修正"——那会改变"什么时候压"）。
function M.text(text)
  if type(text) ~= "string" or text == "" then return 0 end
  local per_token = tonumber(setting("estimate_ascii_per_token", ASCII_PER_TOKEN)) or ASCII_PER_TOKEN
  -- 纯 ASCII 快路：utf8.len 在 C 层把整串扫一遍；字符数 == 字节数 就说明"没有多字节"
  -- （非法 UTF-8 时 utf8.len 回 nil，nil == #text 为假，自然落到下面的慢路，不必额外判一次）。
  if utf8.len(text) == #text then
    return math.ceil(#text / per_token)
  end
  -- 慢路：只数宽字节（\128-\255）的**字节数**，ASCII 数量由差值得到。
  local wide = 0
  for run in text:gmatch("[^\0-\127]+") do
    wide = wide + #run
  end
  local ascii = #text - wide
  return math.ceil(ascii / per_token) + wide
end

--- 一条消息大概几个 token。
---
--- tool_calls 的 `arguments` 一定要算：那是工具调用里最大的那块（一次 edit 的
--- old/new 就可能上千 token），漏掉它会让"这条消息很贵"完全看不出来。
function M.message(msg)
  if type(msg) ~= "table" then return 0 end
  local tokens = tonumber(setting("estimate_per_message", PER_MESSAGE)) or PER_MESSAGE
  tokens = tokens + M.text(text_of(msg.content))
  if type(msg.tool_calls) == "table" then
    for _, call in ipairs(msg.tool_calls) do
      local fn = type(call) == "table" and (call["function"] or call) or {}
      tokens = tokens + M.text(fn.name) + M.text(fn.arguments)
    end
  end
  if type(msg.images) == "table" and #msg.images > 0 then
    -- 图片在请求里是 base64，估算按每张一个固定值：它的大小取决于分辨率，
    -- 而压缩能做的只是"少带几张"。
    tokens = tokens + #msg.images * 800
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
