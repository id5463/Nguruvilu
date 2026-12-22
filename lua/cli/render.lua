-- 事件 → 终端。stdout 只放对话正文，其余全部 stderr，
-- 这样 `ngu -p "..." > answer.md` 落地的就是干净的回答。

local M = {}

-- 两个流各自记"这一行还没断"。`text` 是流式的、不带换行，所以下一次往 stderr
-- 写摘要的人有责任先把它断开，否则摘要会接在一句说到一半的话后面。
local open = { out = false, err = false }

--- 把没断的行断在 stderr 上。
---
--- 换行写给 stderr 而不是顺手写回 stdout：`ngu -p "…" > answer.md` 里，摘要前的
--- 那个换行不属于回答，写进 stdout 就会在正文中间插出空行。
local function close(which)
  if not open[which] then return end
  io.stderr:write("\n")
  io.stderr:flush()
  open[which] = false
end

--- 往 stderr 写一整行摘要。
local function note(line)
  close("out")
  close("err")
  io.stderr:write(line, "\n")
  io.stderr:flush()
end

--- 按字符边界截断。
---
--- 按字节切会把一个汉字劈成两半，终端上剩下的残字比不显示更糟。
local function clip(text, limit)
  if #text <= limit then return text end
  local cut = limit
  while cut > 0 do
    local byte = text:byte(cut + 1)
    if byte == nil or byte < 0x80 or byte > 0xBF then break end
    cut = cut - 1
  end
  return text:sub(1, cut) .. "…"
end

--- 事件里的表要变成人能读的一行。
---
--- 这个仓库的宿主还没装 `json_encode`，落到 `tostring` 就只剩 `table: 0x…`——
--- 参数预览的全部价值在于看出"它要干什么"，指针地址一个字节的信息都没有。
local function render_value(value, depth)
  local kind = type(value)
  if kind == "string" then return ("%q"):format(value) end
  if kind ~= "table" then return tostring(value) end
  if (depth or 0) >= 3 then return "{…}" end
  local keys = {}
  for key in pairs(value) do keys[#keys + 1] = key end
  -- 排序只为一件事：同一份参数两次打印出来必须一样，否则日志无法 diff。
  table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
  local parts = {}
  for _, key in ipairs(keys) do
    parts[#parts + 1] = tostring(key) .. "=" .. render_value(value[key], (depth or 0) + 1)
  end
  return "{" .. table.concat(parts, ",") .. "}"
end

local function encode(value)
  if type(host) == "table" and type(host.json_encode) == "function" then
    local ok, text = pcall(host.json_encode, value)
    if ok and type(text) == "string" then return text end
  end
  return render_value(value)
end

--- 首行 + 截断：一条工具结果常常是几百行，摘要只该占一行。
local function first_line(body)
  if type(body) ~= "string" then return "" end
  return clip(body:match("^[^\r\n]*") or "", 120)
end

local function text_line(ev)
  local delta = ev.delta
  if type(delta) ~= "string" or delta == "" then return end
  close("err")
  io.stdout:write(delta)
  io.stdout:flush()
  open.out = delta:sub(-1) ~= "\n"
end

local function thinking_line(ev)
  local delta = ev.delta
  if type(delta) ~= "string" or delta == "" then return end
  close("out")
  if not open.err then io.stderr:write("… ") end
  io.stderr:write(delta)
  io.stderr:flush()
  open.err = delta:sub(-1) ~= "\n"
end

local function tool_start(ev)
  local name = ev.name or "?"
  local args = ev.args
  local preview = args == nil and "" or clip(encode(args), 160)
  note(("→ %s%s"):format(name, preview == "" and "" or " " .. preview))
end

local function tool_end(ev)
  local mark = ev.ok == false and "✗" or "✓"
  local ms = type(ev.ms) == "number" and (" %dms"):format(math.floor(ev.ms)) or ""
  local body = first_line(ev.body)
  note(("%s %s%s%s"):format(mark, ev.name or "?", ms, body == "" and "" or ": " .. body))
end

local function usage_line(ev)
  local parts = {}
  local function add(label, value)
    if type(value) == "number" then
      parts[#parts + 1] = ("%s %d"):format(label, math.floor(value))
    end
  end
  add("in", ev["in"])
  add("out", ev.out)
  add("cached", ev.cached)
  if #parts == 0 then return end
  note("usage: " .. table.concat(parts, " / "))
end

local function turn_end(ev)
  local parts = {}
  if type(ev.steps) == "number" then parts[#parts + 1] = ("%d steps"):format(ev.steps) end
  if type(ev.tool_calls) == "number" then
    parts[#parts + 1] = ("%d tool calls"):format(ev.tool_calls)
  end
  if type(ev.ms) == "number" then parts[#parts + 1] = ("%.1fs"):format(ev.ms / 1000) end
  note("turn: " .. (#parts > 0 and table.concat(parts, ", ") or "done"))
end

local function session_start(ev)
  local model = ev.model and (" (" .. tostring(ev.model) .. ")") or ""
  note(("session %s%s"):format(ev.session or "?", model))
end

local function session_end(ev)
  note(("session %s closed"):format(ev.session or "?"))
end

local function error_line(ev)
  note("! " .. tostring(ev.message or "error"))
end

local function injection_line(ev)
  local names = type(ev.activated) == "table" and table.concat(ev.activated, ",") or ""
  local budget = type(ev.budget_used) == "number" and (" %d"):format(ev.budget_used) or ""
  note(("inject: %s%s"):format(names, budget))
end

local function compaction_line(ev)
  local parts = {}
  if type(ev.removed) == "number" then parts[#parts + 1] = ("removed %d"):format(ev.removed) end
  if type(ev.kept) == "number" then parts[#parts + 1] = ("kept %d"):format(ev.kept) end
  note("compact: " .. (#parts > 0 and table.concat(parts, ", ") or "-"))
end

-- 下面这几组事件是 loop.lua 真会发的（`compact` / `compact.skipped` / `compact.fallback` /
-- `compact.dropped` / `compact.record_failed` / `prune` / `prune.record_failed` / `packs` /
-- `llm.retry`），以前 HANDLERS 里没有它们 —— 单回合 CLI 会把整条事件 JSON 打到 stderr，
-- 人看到的是一坨 `[compact] {…}`。补成人话：字段取自 loop.lua 的 emit，缺字段就退空。
local function compact_line(ev)
  local parts = {}
  local function add(label, value)
    if type(value) == "number" then parts[#parts + 1] = ("%s %d"):format(label, math.floor(value)) end
  end
  add("msgs", type(ev.from) == "number" and type(ev.to) == "number" and (ev.to - 1) or nil)
  add("before", ev.tokens_before)
  add("after", ev.tokens_after)
  if type(ev.summarized) == "number" then parts[#parts + 1] = ("摘要 %d 段"):format(ev.summarized) end
  if type(ev.pinned) == "number" then parts[#parts + 1] = ("固定 %d 条"):format(ev.pinned) end
  note("compact: " .. (#parts > 0 and table.concat(parts, ", ") or "ok"))
end

local function compact_ok_line(label)
  return function(ev)
    local parts = {}
    if type(ev.reason) == "string" and ev.reason ~= "" then parts[#parts + 1] = ev.reason end
    if type(ev.tokens) == "number" then parts[#parts + 1] = ("%d tokens"):format(math.floor(ev.tokens)) end
    if type(ev.window) == "number" then parts[#parts + 1] = ("窗 %d"):format(math.floor(ev.window)) end
    if type(ev.dropped) == "number" then parts[#parts + 1] = ("丢 %d"):format(ev.dropped) end
    note(label .. ": " .. (#parts > 0 and table.concat(parts, ", ") or "-"))
  end
end

local function prune_line(ev)
  local parts = {}
  if type(ev.pruned) == "number" then parts[#parts + 1] = ("剪 %d 段"):format(ev.pruned) end
  if type(ev.saved_chars) == "number" then parts[#parts + 1] = ("省 %d 字符"):format(math.floor(ev.saved_chars)) end
  if type(ev.tokens) == "number" then parts[#parts + 1] = ("%d tokens"):format(math.floor(ev.tokens)) end
  if type(ev.window) == "number" then parts[#parts + 1] = ("窗 %d"):format(math.floor(ev.window)) end
  note("prune: " .. (#parts > 0 and table.concat(parts, ", ") or "-"))
end

local function packs_line(ev)
  local parts = {}
  if type(ev.generation) == "number" then parts[#parts + 1] = ("代际 %d"):format(ev.generation) end
  if type(ev.tools) == "number" then parts[#parts + 1] = ("%d 个工具"):format(ev.tools) end
  note("packs: " .. (#parts > 0 and table.concat(parts, ", ") or "-"))
end

local function retry_line(ev)
  local parts = {}
  if type(ev.attempt) == "number" then parts[#parts + 1] = ("第 %d 次"):format(ev.attempt) end
  if type(ev.wait_ms) == "number" then parts[#parts + 1] = ("等 %dms"):format(math.floor(ev.wait_ms)) end
  if type(ev.effort) == "string" and ev.effort ~= "" then parts[#parts + 1] = ("effort→" .. ev.effort) end
  local reason = type(ev.reason) == "string" and first_line(ev.reason) or ""
  note("重试: " .. (#parts > 0 and table.concat(parts, ", ") or "-") .. (reason == "" and "" or (" · " .. reason)))
end

local HANDLERS = {
  text = text_line,
  thinking = thinking_line,
  ["tool.start"] = tool_start,
  ["tool.end"] = tool_end,
  usage = usage_line,
  ["turn.end"] = turn_end,
  ["session.start"] = session_start,
  ["session.end"] = session_end,
  error = error_line,
  injection = injection_line,
  compaction = compaction_line,
  compact = compact_line,
  ["compact.skipped"] = compact_ok_line("跳过压缩"),
  ["compact.fallback"] = compact_ok_line("摘要失败，退回裁剪"),
  ["compact.dropped"] = compact_ok_line("硬截断"),
  ["compact.record_failed"] = function(ev) note("压缩记录没写进去: " .. tostring(ev.reason or "?")) end,
  prune = prune_line,
  ["prune.record_failed"] = function(ev) note("剪枝记录没写进去: " .. tostring(ev.reason or "?")) end,
  packs = packs_line,
  ["llm.retry"] = retry_line,
}

--- 把一个事件写到 stdout 或 stderr。
---
--- 未知事件不丢弃：整条 JSON 打到 stderr，新事件类型在修渲染之前也看得见。
function M.event(ev)
  if type(ev) ~= "table" then
    error(("cli.render.event: 需要事件表，收到 %s"):format(type(ev)), 2)
  end
  local kind = ev.ev
  if type(kind) ~= "string" or kind == "" then
    error("cli.render.event: 事件缺 ev 字段", 2)
  end
  local handler = HANDLERS[kind]
  if handler then return handler(ev) end
  note("[" .. kind .. "] " .. encode(ev))
end

return M
