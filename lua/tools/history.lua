-- history 工具：让模型翻这段对话的**原始记录**（含被压缩/剪枝掉的旧消息）。
--
-- # 为什么必须有这个工具
--
-- 压缩（摘要）和剪枝只改"模型当前看到的视图"：`session.load` 按 compaction / prune
-- 记录把历史折叠成摘要 + 头尾指针。原始消息一直 append-only 留在
-- `<home>/sessions/<id>.jsonl` 里，但**模型自己看不到**：
--   · 摘要漏写的事实、被压掉的那段原话；
--   · 被剪掉的 tool 输出中间那几十万字符（只想确认一段日志/一个报错时）。
-- 有 history 工具，模型可以按关键词、序号窗口、或字节分片去读原文，而不是只能
-- 重跑命令（重跑有副作用）或靠猜。
--
-- # 为什么直接走 session.read
--
-- 内核 `session.read` 读的就是 JSONL 原文（不解折叠），编号 `idx` 与 UI/CLI 一致。
-- 这里只做三件事：定位当前会话、把结果排成可读文本、标出每条在当前视图里的状态
-- （当前可见 / 已剪短 / 已被压缩或省略）——让模型知道"这条现在不在你眼前"。

local M = {}

local text_util = require("text")

local TOTAL_BUDGET = 24000
local DEFAULT_PER_MESSAGE = 1200
local DEFAULT_COUNT = 12
local MAX_COUNT = 50

local function trim(text)
  return (tostring(text or ""):gsub("^%s+", ""):gsub("%s+$", ""))
end

local function session_now()
  local scope = package.loaded["pack.scope"]
  if type(scope) == "table" and type(scope.session) == "function" then
    local ok, id = pcall(scope.session)
    if ok and type(id) == "string" and id ~= "" then return id end
  end
  local env = type(host.env) == "function" and host.env("NGU_SESSION") or nil
  return type(env) == "string" and env ~= "" and env or nil
end

local function module_of(name)
  local found = package.loaded[name]
  if type(found) == "table" then return found end
  local ok, loaded = pcall(require, name)
  return ok and type(loaded) == "table" and loaded or nil
end

local function text_of(content)
  if type(content) == "string" then return content end
  if type(content) ~= "table" then return tostring(content or "") end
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

-- 不切开 UTF-8 序列的截断位置（<= at 的最大字节位置）。
local function boundary_before(text, at)
  at = math.min(math.max(at, 0), #text)
  while at > 0 and at < #text do
    local byte = text:byte(at + 1)
    if byte and byte >= 0x80 and byte < 0xC0 then at = at - 1 else break end
  end
  return at
end

local function clip(text, limit)
  if limit <= 0 or #text <= limit then return text, false end
  local head = boundary_before(text, math.floor(limit * 2 / 3))
  local tail = boundary_before(text, #text - (limit - head))
  if tail <= head then return text:sub(1, head), true end
  return ("%s\n…（省略 %d 字节；要更多用 at=<序号> offset=<字节> chars=<长度> 分片读，或 grep 找细节）…\n%s")
    :format(text:sub(1, head), #text - head - (#text - tail), text:sub(tail + 1)), true
end

local function around_needle(text, needle, limit)
  local at = text:find(needle, 1, true)
  if not at then return clip(text, limit) end
  local half = math.floor(limit / 2)
  local lo = boundary_before(text, math.max(1, at - half))
  local hi = math.min(#text, at + #needle + half)
  if lo > 1 then lo = boundary_before(text, lo - 1) + 1 end
  if hi < #text then hi = boundary_before(text, hi) end
  local body = text:sub(lo, hi)
  local prefix = lo > 1 and ("…[第 %d 字节起] "):format(at) or ""
  local suffix = hi < #text and "…" or ""
  return prefix .. body .. suffix, true
end

-- 当前折叠视图（摘要 + 剪短后的 tool 回显）；拿不到就不标状态，不影响读原文。
local function folded_view(sid)
  local session = module_of("session")
  if not session or type(session.load) ~= "function" then return nil end
  local ok, loaded = pcall(session.load, sid)
  if ok and type(loaded) == "table" and type(loaded.messages) == "table" then return loaded.messages end
  return nil
end

local function statuser(sid)
  local record = module_of("compact.record")
  local folded = folded_view(sid)
  if not folded or not record or type(record.anchor) ~= "function" then
    return function() return nil end
  end
  local visible, clipped = {}, {}
  for _, msg in ipairs(folded) do
    if type(msg) == "table" then
      local anchor = record.anchor(msg)
      if anchor then visible[anchor] = true end
      if msg.role == "tool" and type(msg.tool_call_id) == "string" then
        clipped[msg.tool_call_id] = msg
      end
    end
  end
  return function(raw)
    if type(raw) ~= "table" then return nil end
    local anchor = record.anchor(raw)
    if anchor and visible[anchor] then return "当前可见" end
    if raw.role == "tool" and type(raw.tool_call_id) == "string" then
      local view = clipped[raw.tool_call_id]
      if view and #text_of(view.content) < #text_of(raw.content) then
        return ("已剪短（原 %d 字符 → 视图里 %d 字符）"):format(#text_of(raw.content), #text_of(view.content))
      end
    end
    return "已被压缩/省略（原文只在这里）"
  end
end

local function calls_of(msg)
  if type(msg.tool_calls) ~= "table" or #msg.tool_calls == 0 then return nil end
  local parts = {}
  for _, call in ipairs(msg.tool_calls) do
    if type(call) == "table" then
      local fn = type(call["function"]) == "table" and call["function"] or call
      parts[#parts + 1] = ("%s(%s)"):format(tostring(fn.name or "?"), text_util.clip(trim(fn.arguments or ""), 120))
    end
  end
  return table.concat(parts, "; ")
end

local function render_row(row, status_of, args, needle)
  local idx = tonumber(row.idx)
  local role = tostring(row.role or "?")
  local head = "#" .. tostring(idx or "?") .. " " .. role
  if type(row.name) == "string" and row.name ~= "" then head = head .. " name=" .. row.name end
  if type(row.tool_call_id) == "string" and row.tool_call_id ~= "" then head = head .. " tc=" .. row.tool_call_id end
  local status = status_of(row)
  if type(status) == "string" then head = head .. "  [" .. status .. "]" end
  local body = text_of(row.content)
  -- session.read 的 grep 搜的是整条记录（含 assistant 的 reasoning 思考字段），但
  -- 这里只渲染 content。命中在思考里时，不点明的话模型会看到"一行没有关键词的
  -- 命中"、以为 grep 坏了，然后反复重搜。所以命中在 reasoning 时把它单独说出来。
  local thinking = type(row.reasoning) == "string" and row.reasoning or ""
  local hit_in_thinking = needle ~= nil and needle ~= ""
    and body:find(needle, 1, true) == nil and thinking:find(needle, 1, true) ~= nil
  if hit_in_thinking then head = head .. "  [命中在 reasoning 思考字段，不在正文]" end
  local limit = tonumber(args.max_chars) or (args.full == true and 20000 or DEFAULT_PER_MESSAGE)
  limit = math.max(200, math.min(20000, limit))
  local shown
  if needle and (body:find(needle, 1, true) ~= nil) then
    shown = around_needle(body, needle, math.max(limit, #needle + 200))
  else
    shown, _ = clip(body, limit)
  end
  local lines = { head }
  if hit_in_thinking then
    for line in (around_needle(thinking, needle, math.max(limit, #needle + 200)) .. "\n"):gmatch("(.-)\n") do
      lines[#lines + 1] = "  ▸(思考) " .. line
    end
  end
  if body ~= "" then
    for line in (shown .. "\n"):gmatch("(.-)\n") do lines[#lines + 1] = "  " .. line end
  end
  local calls = calls_of(row)
  if calls then lines[#lines + 1] = "  调用：" .. calls end
  return table.concat(lines, "\n")
end

--- 读当前对话的原始记录。返回一段给模型看的文本。
function M.history(args)
  args = type(args) == "table" and args or {}
  local sid = session_now()
  if not sid then return "history：找不到当前会话 id（这个工具只能在对话里用）。" end
  local session = module_of("session")
  if not session or type(session.read) ~= "function" then return "history：内核里没有 session.read。" end

  local status_of = statuser(sid)

  -- 分片读一条长消息：at + offset + chars
  if args.at ~= nil then
    local at = tonumber(args.at)
    if not at then return "history：at 要是消息序号（数字）。" end
    local ok, got = pcall(session.read, sid, { from = at, count = 1 })
    if not ok then return "history：读会话失败：" .. tostring(got) end
    local row = type(got.messages) == "table" and got.messages[1] or nil
    if not row then return ("history：第 %d 条没有（共 %s 条）。"):format(at, tostring(got.total)) end
    local body = text_of(row.content)
    local offset = math.max(0, math.floor(tonumber(args.offset) or 0))
    local chars = math.max(1, math.min(20000, math.floor(tonumber(args.chars) or 4000)))
    -- offset 超过正文长度时不能静静回一个空片：模型会以为"这条没有内容"，而真相是
    -- 分片起点给大了（边界：正文长度 是 #body）。说清楚，并提示从哪儿重来。
    if offset >= #body and #body > 0 then
      return ("history：第 %d 条的正文只有 %d 字节，offset=%d 已经超出；从 offset=0 或 max_chars 重读（或用 grep 定位）。")
        :format(at, #body, offset)
    end
    offset = boundary_before(body, offset)
    local stop = boundary_before(body, math.min(#body, offset + chars))
    local slice = body:sub(offset + 1, stop)
    local lines = {
      ("会话 %s 原始记录 第 %d/%s 条（role=%s%s），正文 %d 字节，显示 %d..%d："):format(
        sid, at, tostring(got.total), tostring(row.role), status_of(row) and ("，" .. status_of(row)) or "",
        #body, offset + 1, stop),
    }
    -- 只有思考的助手消息：content 是空的，正文显示为空会读成"这条消息是空的"。
    if #body == 0 and type(row.reasoning) == "string" and row.reasoning ~= "" then
      lines[#lines + 1] = ("  （这条的 content 为空，reasoning 思考字段 %d 字节；内容在思考里，用 grep 能搜到）"):format(#row.reasoning)
    end
    for line in (slice .. "\n"):gmatch("(.-)\n") do lines[#lines + 1] = "  " .. line end
    return table.concat(lines, "\n")
  end

  local opts = { from = 1, count = DEFAULT_COUNT }
  local needle = nil
  if args.grep ~= nil and trim(args.grep) ~= "" then
    needle = tostring(args.grep)
    opts = { grep = needle }
  elseif args.around ~= nil and trim(args.around) ~= "" then
    local around = args.around
    if type(around) == "string" and tonumber(around) then around = tonumber(around) end
    opts = { around = around, radius = tonumber(args.radius) or 3 }
  else
    opts.from = tonumber(args.from) or 1
    opts.count = math.max(1, math.min(MAX_COUNT, math.floor(tonumber(args.count) or DEFAULT_COUNT)))
  end

  local ok, got = pcall(session.read, sid, opts)
  if not ok then return "history：读会话失败：" .. tostring(got) end
  local rows = type(got.messages) == "table" and got.messages or {}
  local header
  if needle then
    header = ("会话 %s 原始记录 grep %q：命中 %d 条（共 %s 条消息）。"):format(sid, needle, #rows, tostring(got.total))
  elseif opts.around ~= nil then
    header = ("会话 %s 原始记录：以 %s 为中心，取到 %d 条（共 %s 条）。"):format(sid, tostring(opts.around), #rows, tostring(got.total))
  else
    header = ("会话 %s 原始记录：第 %s 条起 %d 条（共 %s 条消息；当前视图可能只有折叠后的摘要/剪短回显，这里是原文）。")
      :format(sid, tostring(opts.from), #rows, tostring(got.total))
  end
  local out = { header }
  if #rows == 0 then
    out[#out + 1] = "（没有命中/没有消息）"
    return table.concat(out, "\n")
  end
  local used = #header
  local hidden = 0
  for index, row in ipairs(rows) do
    local rendered = render_row(row, status_of, args, needle)
    if used + #rendered > TOTAL_BUDGET and index > 1 then
      hidden = #rows - index + 1
      break
    end
    out[#out + 1] = rendered
    used = used + #rendered
  end
  if hidden > 0 then
    local last = tonumber(rows[#rows - hidden].idx)
    out[#out + 1] = ("（总输出预算 %d 字符，还有 %d 条没显示；用 from=%d 或 count 继续，或 grep 精确定位）")
      :format(TOTAL_BUDGET, hidden, (last or 0) + 1)
  end
  out[#out + 1] = "状态说明：当前可见 / 已剪短（视图里是头尾+指针）/ 已被压缩或省略（原文只在这里）。"
  return table.concat(out, "\n")
end

return M
