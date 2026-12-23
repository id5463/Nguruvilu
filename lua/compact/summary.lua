-- 摘要：把一段历史变成给下一个模型的交接单。
--
-- # 为什么是"重放原话"而不是"转写成一段文字"
--
-- 上一版把历史逐条转成 `[role] 正文` 的纯文本，再让模型读那段文本。两个代价：
-- ① 转写本身就是一次有损压缩，模型看到的是它自己写过的回显的二手描述；
-- ② 转写成的单条 user 消息和上一次真实请求没有任何公共前缀，缓存全冷。
--
-- DSH 的做法是把**被压那段原样重放**（system 和 tools 也带上），只在末尾追加
-- 一条指令 —— 辅助调用于是成了上一次真实请求的真前缀，只有尾巴是冷的。这里照做：
-- 请求体里的消息就是历史里的消息，一条不改（只把过大的工具回显剪短）。
--
-- # 八段骨架
--
-- 空小节写 `(none)` 而不是省略：省掉一节之后，下一次压缩就再也不知道那一节本该
-- 存在。骨架固定，退化只可能发生在内容密度上，不会发生在形状上。
--
-- # 旧摘要必须是"合并"，不是"照抄"
--
-- 一段历史被压过之后再压，被压区间里必然躺着上一份交接单。指令里明写：那是
-- PRIOR checkpoint，保留仍然成立的事实、丢掉过期的、合并成**一份**同结构的摘要。
-- 少了这条，每次压缩都是"把摘要再摘要一遍"，三五次之后用户最初的要求就没了。

local M = {}

-- 上一版真包清单的标题，质量校验照它查。
-- 八节，每节带一行"题干"。只有标题时模型只看见八个名词，不知道这一节该写什么；
-- 带上方括号里那句话，八段就变成八道具体的填空题。这段题干照抄 DSH
-- （packages/compaction/compaction-basic/src/summarizer.ts:36-58）。
local SECTIONS = {
  { name = "Primary Request and Intent",
    hint = "the user's original and evolving goals; quote verbatim where the exact wording matters" },
  { name = "Key Technical Concepts",
    hint = "technologies, frameworks, patterns, and conventions in play" },
  { name = "Files and Code",
    hint = "exact path: why it matters, key changes or snippets" },
  { name = "Errors and Fixes",
    hint = "error: how it was resolved, plus any related user feedback" },
  { name = "Pending Jobs",
    hint = "explicitly requested work not yet completed" },
  { name = "Current Work",
    hint = "precisely what was in progress at this checkpoint" },
  { name = "Next Step",
    hint = 'the single next action, directly in line with the most recent request, or "(none)"' },
  { name = "Critical Context",
    hint = "decisions and their rationale, constraints, user preferences, open questions, data needed to continue" },
}

local HEADINGS = (function()
  local lines = {}
  for _, section in ipairs(SECTIONS) do
    lines[#lines + 1] = "## " .. section.name
    lines[#lines + 1] = "- [" .. section.hint .. "]"
    lines[#lines + 1] = ""
  end
  return table.concat(lines, "\n")
end)()

local FRESH = "You are a compaction engine for an AI coding assistant. Condense the "
  .. "conversation ABOVE into a checkpoint that lets another model resume the work with no "
  .. "loss of essential context.\n\n"
  .. "Output EXACTLY this Markdown structure, every section in order. Use terse bullets, never "
  .. "prose paragraphs. Write \"(none)\" for an empty section — never drop a section.\n\n"
  .. HEADINGS .. "\n\nRules:\n"
  .. "- Reply in the user's language: the language their own messages are written in. Keep code, "
  .. "paths and error strings exactly as they appear.\n"
  .. "- Preserve exact file paths, commands, error strings, identifiers, numbers and function "
  .. "signatures. Never paraphrase them.\n"
  .. "- Preserve what the user explicitly demanded, especially corrections to earlier work — "
  .. "quote the correction verbatim.\n"
  .. "- If the conversation already contains a \"[summary of earlier conversation]\" block, it is "
  .. "a PRIOR checkpoint: keep the facts that are still true, drop stale ones, and merge newer "
  .. "information into ONE consolidated summary under the same structure.\n"
  .. "- Do not invent anything. If something is unknown or unverified, say so plainly.\n"
  .. "- Keep it under roughly 1200 words.\n"
  .. "- Do not mention this request or that the context was compacted.\n"
  .. "- Output only the checkpoint text; do not call any tool."

local MERGE = "You are UPDATING an existing handoff summary with what has happened since. "
  .. "This is not a rewrite.\n\n"
  .. "Use the same eight headings, in the same order, and write \"(none)\" for an empty "
  .. "section.\n\n"
  .. HEADINGS .. "\n\nRules:\n"
  .. "- Reply in the user's language; keep code, paths and error strings exactly as they appear.\n"
  .. "- Keep every fact from the existing summary that is still true. Do not reword what is "
  .. "already correct.\n"
  .. "- Add what the new events established. If they prove something in the old summary wrong, "
  .. "correct it and say \"was X, now Y\" — do not silently drop the old claim.\n"
  .. "- Preserve exact file paths, commands, error strings, identifiers, numbers and signatures.\n"
  .. "- Do not invent anything. If something is unknown or unverified, say so plainly.\n"
  .. "- Keep it under roughly 1200 words.\n"
  .. "- Output only the eight sections; do not call any tool."

-- 单条工具回显的字节上限。这是 pruner 的替身：真实实现里它是"模型无关的预处理，
-- 剪完重测、够用就不叫模型"，这里至少保证一条 5 MB 的回显不会把摘要请求撑爆。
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
local DEFAULT_MESSAGE_CHARS = 4000

-- 一次请求最多装多少 token 的被压段。超过就分块重放。
local DEFAULT_CHUNK_TOKENS = 30000

-- 事实栏最多列多少条。它要短到不会自己变成噪声。
local MAX_FACTS = 40

local function boundary(text, at)
  at = math.min(math.max(at, 0), #text)
  while at < #text and text:byte(at + 1) >= 0x80 and text:byte(at + 1) < 0xC0 do
    at = at + 1
  end
  return at
end

-- 头 2/3 尾 1/3：命令和它们的结论各在两头，中间的多半是重复的输出。
local function clip(text, limit)
  if limit <= 0 or #text <= limit then return text end
  local head = boundary(text, math.floor(limit * 2 / 3))
  local tail = boundary(text, #text - math.floor(limit / 3)) + 1
  if tail > #text then return text:sub(1, head) end
  return ("%s\n…（省略 %d 字节）…\n%s"):format(
    text:sub(1, head), tail - head - 1, text:sub(tail)
  )
end

local function text_of(content)
  if type(content) == "string" then return content end
  if type(content) ~= "table" then return "" end
  local parts = {}
  for _, part in ipairs(content) do
    parts[#parts + 1] = type(part) == "table" and (part.text or "") or tostring(part)
  end
  return table.concat(parts, "\n")
end

-- 内部形状是扁平的 `{id, name, arguments}`；OpenAI 那种 `{function = {...}}` 也认，
-- 因为历史里两种都可能出现。
local function call_of(call)
  if type(call) ~= "table" then return nil end
  local fn = type(call["function"]) == "table" and call["function"] or call
  return { name = fn.name, arguments = fn.arguments }
end

-- 摘要素材片段：纯文本（[角色] + 剪短正文 + 工具调用清单），不带 tool_calls/role=tool 协议结构。
-- 为什么不能原样重放内部消息（2026-12-23 真网关复现）：
--   summary 按 token 预算切 group 时不看 tool_calls 边界，会把 assistant(4 个 tool_calls) 的
--   前 2 个结果留在本块、后 2 个切到下一块，再在末尾接一条 user 指令 → 本块末尾 2 个 tool_calls
--   没收齐（HTTP 400）、下一块开头又是孤立 tool（也 HTTP 400）。s1797707528 同一 chunk 1
--   连续 21 次 400；把同一块转成纯文本单条 user 后真网关 20s 200 OK。
-- 摘要模型要做的是读这段对话写交接单，不需要 tool 协议结构。
local function replay(msg, limit)
  if type(msg) ~= "table" then return nil end
  local role = tostring(msg.role or "?")
  local label = role == "tool"
    and ("tool result (" .. tostring(msg.name or msg.tool_call_id or "?") .. ")")
    or role
  local parts = {}
  local body = text_of(msg.content)
  if body ~= "" then parts[#parts + 1] = clip(body, limit) end
  if role == "assistant" and type(msg.tool_calls) == "table" and #msg.tool_calls > 0 then
    local calls = {}
    for _, c in ipairs(msg.tool_calls) do
      local fn = call_of(c)
      calls[#calls + 1] = ("- %s(%s)"):format(
        tostring(fn and fn.name or "?"), tostring(fn and fn.arguments or ""))
    end
    parts[#parts + 1] = clip(table.concat(calls, "\n"), limit)
  end
  local content = table.concat(parts, "\n")
  if content == "" then content = "(empty)" end
  return { role = "user", content = ("[" .. label .. "]\n" .. content) }
end

-- 把一组纯文本片段合成**单条 user 消息**（前面可带旧摘要头，末尾带指令）：只有 1 条 user，
-- 没有任何 tool 角色或 tool_calls，怎么切分都不会产生配对错误。
local function pack_one_user(pieces, instruction, prior)
  local blocks = {}
  if type(prior) == "string" and prior ~= "" then blocks[#blocks + 1] = prior end
  for _, one in ipairs(pieces) do blocks[#blocks + 1] = one.content end
  blocks[#blocks + 1] = instruction
  return { { role = "user", content = table.concat(blocks, "\n\n") } }
end

-- 从历史里抽精确字符串。这是"不能交给模型转述"的那部分：路径、命令。
local function facts_of(messages)
  local seen, files, commands = {}, {}, {}
  local function add(list, value)
    value = (tostring(value):gsub("^%s+", ""):gsub("%s+$", ""))
    if value == "" or #value > 200 or seen[value] then return end
    seen[value] = true
    if #list < (tonumber(setting("compact_max_facts", MAX_FACTS)) or MAX_FACTS) then list[#list + 1] = value end
  end
  for _, msg in ipairs(messages) do
    if type(msg) == "table" then
      for _, call in ipairs(type(msg.tool_calls) == "table" and msg.tool_calls or {}) do
        local fn = call_of(call)
        local raw = fn and tostring(fn.arguments or "") or ""
        local path = raw:match('"path"%s*:%s*"([^"]+)"') or raw:match('"file_path"%s*:%s*"([^"]+)"')
        if path then add(files, path) end
        local command = raw:match('"command"%s*:%s*"([^"]+)"')
        if command then add(commands, (command:gsub("\\n.*$", ""))) end
      end
      -- 正文里点名过的路径也算：`bash` 的输出常常是唯一记得住那个文件的地方。
      for path in text_of(msg.content):gmatch('([%w_%-%./\\:]+%.[%a][%w]?[%w]?)') do
        if path:find("[/\\]") and #path > 5 then add(files, path) end
      end
    end
  end
  if #files == 0 and #commands == 0 then return nil end
  local lines = { "## Facts (extracted verbatim by the kernel, not summarized)" }
  for _, one in ipairs(files) do lines[#lines + 1] = "- file: " .. one end
  for _, one in ipairs(commands) do lines[#lines + 1] = "- cmd: " .. one end
  return table.concat(lines, "\n")
end

local function model_of(model)
  if type(model) == "table" then model = model.name or model.id end
  if type(model) ~= "string" or model == "" then error("compact.summary: 缺 model", 3) end
  return model
end

local function send(client, request, on_event)
  local stream = type(client) == "table" and client.stream or client
  if type(stream) ~= "function" then
    error("compact.summary: client 必须是 llm.stream 或带 stream 的表", 3)
  end
  return stream(request, on_event)
end

local function collect(client, request)
  local chunks, reason, sidetracked = {}, nil, false
  local done, err = send(client, request, function(event)
    local kind = type(event) == "table" and event.kind or nil
    if kind == "text" then
      chunks[#chunks + 1] = event.delta or ""
    elseif kind == "tool_call" then
      sidetracked = true
    elseif kind == "stop" then
      reason = tostring(event.reason or ""):lower()
    end
    return true
  end)
  if done == nil then return nil, err or "client 没有返回值" end
  return table.concat(chunks), reason, sidetracked
end

local function accept(reply)
  local trimmed = (reply or ""):match("^%s*(.-)%s*$")
  local fenced = trimmed:match("^```[^\n]*\n(.-)```$")
  if fenced then return (fenced:match("^%s*(.-)%s*$")) end
  return trimmed
end

-- 结构校验：八段少了一半以上，说明模型没照做 —— 那份摘要下一次没法被"更新"。
local function structured(text)
  local found = 0
  for _, section in ipairs(SECTIONS) do
    if text:find("## " .. section.name, 1, true) then found = found + 1 end
  end
  return found >= #SECTIONS - 3
end

local function usable(text, reason, sidetracked)
  if sidetracked then return false, "去调工具了" end
  local body = accept(text)
  if body == "" then return false, "空的" end
  if type(reason) == "string" and reason:find("length", 1, true) then
    return false, "被截断了（stop=length）"
  end
  if not structured(body) then return false, "结构不对（八段标题缺太多）" end
  return true
end

-- 发一次摘要请求。`messages` 是**内部形状**的消息数组，原样重放。
local function ask(client, model, messages, attempts)
  local request = { model = model, stream = true, messages = messages }
  local complaint = "一次都没跑"
  for attempt = 1, attempts do
    local text, reason, sidetracked = collect(client, request)
    if text == nil then
      complaint = ("第 %d 次：%s"):format(attempt, tostring(reason))
    else
      local ok, why = usable(text, reason, sidetracked)
      if ok then return accept(text) end
      complaint = ("第 %d 次：%s"):format(attempt, why)
    end
  end
  return nil, complaint
end

--- 生成交接摘要。
---
--- `opts.previous` 有值时做**增量更新**（在旧交接单上补），否则新建。
--- `opts.chunk_tokens` 限一次请求装多少，超了自动分块再合并。
--- 拿不到可用摘要就抛错，让调用方原样保留历史。
function M.summary(opts)
  if type(opts) ~= "table" then error("compact.summary: 参数必须是表", 2) end
  if type(opts.messages) ~= "table" or #opts.messages == 0 then
    error("compact.summary: 没有可摘要的消息", 2)
  end
  local model = model_of(opts.model)
  local limit = opts.message_chars or DEFAULT_MESSAGE_CHARS
  local attempts = opts.attempts or 2
  local estimate = package.loaded["compact.estimate"]
  local budget = opts.chunk_tokens or DEFAULT_CHUNK_TOKENS
  local facts = facts_of(opts.messages)

  -- 重放用的消息：原样，只把过大的回显剪短。
  local replay_of = {}
  local used = 0
  for _, msg in ipairs(opts.messages) do
    local one = replay(msg, limit)
    if one then
      replay_of[#replay_of + 1] = one
      used = used + (estimate and estimate.message(one) or 0)
    end
  end
  if #replay_of == 0 then error("compact.summary: 这段历史里没有任何可读内容", 2) end

  local instruction = opts.previous and MERGE or FRESH

  -- 装得下：单条 user 消息装下（旧摘要 + 全部转写 + 指令）。
  if used <= budget then
    local prior = nil
    if opts.previous then
      prior = "An existing handoff summary:\n\n" .. opts.previous .. "\n\n---\n\nWhat happened since:"
    end
    local messages = pack_one_user(replay_of, instruction, prior)
    local body, why = ask(opts.client, model, messages, attempts)
    if not body then
      error(("compact.summary: %d 次都没拿到可用摘要（%s）"):format(attempts, tostring(why)), 2)
    end
    if facts then body = body .. "\n\n" .. facts end
    return body, { chunks = 1, replayed = #replay_of }
  end

  -- 装不下：纯文本片段按 token 分块（不会拆散 tool 组），每块合成单条 user 请求，逐块合并。
  local groups, chunk, chunk_tokens = {}, {}, 0
  for _, one in ipairs(replay_of) do
    local cost = estimate and estimate.message(one) or 0
    if #chunk > 0 and chunk_tokens + cost > budget - 500 then
      groups[#groups + 1] = chunk
      chunk, chunk_tokens = {}, 0
    end
    chunk[#chunk + 1] = one
    chunk_tokens = chunk_tokens + cost
  end
  if #chunk > 0 then groups[#groups + 1] = chunk end

  local running = opts.previous
  for index, group in ipairs(groups) do
    local prior, prompt
    if running then
      prior = ("An existing handoff summary:\n\n%s\n\n---\n\nWhat happened since (part %d of %d):")
        :format(running, index, #groups)
      prompt = MERGE
    else
      prior = ("Conversation transcript (part %d of %d):"):format(index, #groups)
      prompt = FRESH
    end
    local head = pack_one_user(group, prompt, prior)
    local got, why = ask(opts.client, model, head, attempts)
    if not got then
      error(("compact.summary: 第 %d 块没拿到摘要（%s）"):format(index, tostring(why)), 2)
    end
    running = got
  end
  if facts then running = running .. "\n\n" .. facts end
  return running, { chunks = #groups, replayed = #replay_of }
end

M.facts_of = facts_of

return M
