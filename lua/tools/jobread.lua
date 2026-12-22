-- 子代理 / 后台作业日志的"可读尾段"。
--
-- 子代理是用 `ngu --json` 跑的一整个 agent，日志是逐行事件 JSON：
--   {"ev":"thinking","delta":…}  思考增量（占 98%：job-240 尾段 2MB 里 32507/33200 条）
--   {"ev":"text","delta":…}      正文增量
--   {"ev":"tool.start",name,args,…} / {"ev":"tool.end",ok,ms,body,…}
--   {"ev":"turn.end",steps,tool_calls} / {"ev":"session.end"} / {"ev":"error",message}
--
-- 两个现实教训（2026-12-21，服务端）：
--   1. 日志会长到 60MB（job-233 63.5MB / job-241 51.5MB / job-240 34.5MB）。
--      以前 delegate_check 和 jobs.take 都 host.fs.read 整份再逐行解码 —— 26 次 check、
--      每次几十 MB；jobs.output 也一样。现在只读尾部（host.fs.read_tail，默认 1MB）。
--   2. thinking 行占 ~98%，且解码它们没有信息量：先按子串跳过，不解 JSON，剩下的
--      正文/工具事件只有 ~1-2%，解析是毫秒级。

local M = {}

local text_util = require("text")

local DEFAULT_BYTES = 1024 * 1024
local MAX_BYTES = 4 * 1024 * 1024

local function raw_tail(path, bytes)
  bytes = tonumber(bytes) or DEFAULT_BYTES
  if bytes < 4096 then bytes = 4096 end
  if bytes > MAX_BYTES then bytes = MAX_BYTES end
  if type(host.fs.read_tail) == "function" then
    local text, err = host.fs.read_tail(path, math.floor(bytes))
    if type(text) ~= "string" then return nil, tostring(err or "读取失败") end
    -- 单行巨型文件（整份没有换行）时 read_tail 回空串：它把"从中间切进来的半行"整段
    -- 丢掉，找不到换行就什么都不剩（host/fs/read.rs 的 None => bytes.clear()）。而
    -- 超长单行正是常态——模型一口气吐的正文就是一行 {"ev":"text","delta":…}。实测
    -- 480KB 单行：read_tail 读到 0 字节 → delegate_check 报"还没有正文"、其实答案
    -- 就在文件里。空串而且文件确实非空时改整份读：这个分支只在"尾段里一个换行都
    -- 没有"时才会走到，而那种文件本身就 ≤ 尾段大小量级，不是 60MB 那种要省的对象。
    if text == "" then
      local dir, name = path:match("^(.*)[/\\]([^/\\]+)$")
      local size = 0
      if dir then
        for _, entry in ipairs(host.fs.list(dir) or {}) do
          if not entry.is_dir and entry.name == name then size = entry.size or 0 break end
        end
      end
      if size > 0 and size <= MAX_BYTES then
        local whole = host.fs.read(path)
        if type(whole) == "string" then return whole, nil end
        -- read 要求合法 UTF-8（整份读不进就退回逐行，read_lines 会丢半行也丢非法行）。
        local lines = host.fs.read_lines(path, 1, 0)
        if type(lines) == "table" and #lines > 0 then
          return table.concat(lines, "\n") .. "\n", nil
        end
      end
      if size > MAX_BYTES then
        -- 一行就超过 4MB 的日志：不整份读（那是 read_tail 存在的理由），也不静默
        -- 回空串让人以为"它什么都没说"。
        return nil, ("日志只有一行且超过 %d 字节上限：%s"):format(MAX_BYTES, tostring(path))
      end
    end
    return text, nil
  end
  -- 老宿主兜底：整份读（慢），只在没有 read_tail 时走到。
  local text = host.fs.read(path)
  if type(text) ~= "string" then return nil, "读不了 " .. tostring(path) end
  return text, nil
end

local function is_thinking(line)
  return line:find('"ev":"thinking"', 1, true) ~= nil or line:find('"ev": "thinking"', 1, true) ~= nil
end

--- 解析一段日志尾段里的事件。
--- 默认跳过 thinking 行（不计入 out，只计 in `thinking` 条数）；opts.thinking=true 才解码进来。
--- 返回 events, thinking_条数, json_行总数。
function M.events(text, opts)
  opts = type(opts) == "table" and opts or {}
  local out, thinking, total = {}, 0, 0
  for line in tostring(text or ""):gmatch("[^\n]+") do
    local trimmed = line:match("^%s*(.-)%s*$")
    if trimmed:sub(1, 1) == "{" then
      total = total + 1
      if not opts.thinking and is_thinking(trimmed) then
        thinking = thinking + 1
      else
        local ok, decoded = pcall(host.json_decode, trimmed)
        if ok and type(decoded) == "table" and type(decoded.ev) == "string" then
          out[#out + 1] = decoded
        end
      end
    end
  end
  return out, thinking, total
end

--- 日志尾段摘要（给 delegate_check 用）：只读尾部，绝不整份读。
---
--- 返回 { answer, tools, last_tool, failure, session, steps, calls, done, thinking, events, thinking_total }
--- answer 是整个尾段里的 text 增量拼起来的正文（--json 一个 job 通常一轮）。
function M.summary(path, opts)
  opts = type(opts) == "table" and opts or {}
  local text, err = raw_tail(path, opts.bytes)
  if not text then return nil, err end
  local events, thinking, total = M.events(text)
  local texts = {}
  local summary = {
    answer = "", tools = 0, last_tool = nil, failure = nil, session = nil,
    steps = nil, calls = nil, done = false, thinking = thinking, events = #events, json_lines = total,
  }
  for _, ev in ipairs(events) do
    local kind = ev.ev
    if kind == "text" and type(ev.delta) == "string" then
      texts[#texts + 1] = ev.delta
    elseif kind == "tool.start" then
      summary.tools = summary.tools + 1
      summary.last_tool = ev.name or summary.last_tool
    elseif kind == "session.start" then
      summary.session = ev.session
    elseif kind == "turn.end" then
      summary.done = true
      summary.steps = ev.steps
      summary.calls = ev.tool_calls
    elseif kind == "session.end" then
      summary.done = true
    elseif kind == "error" then
      summary.failure = tostring(ev.message or "错误")
    end
  end
  summary.answer = table.concat(texts)
  return summary
end

local function hint_of(args)
  if type(args) ~= "table" then return "" end
  local value = args.command or args.path or args.query or args.pattern or args.action or ""
  if type(value) ~= "string" then return "" end
  value = value:gsub("%s+", " ")
  -- 走 text.clip，不用 value:sub(1, 90)：中文命令切在第 90 字节会落在某个字中间，
  -- 这一行随后会被 delegate_check / jobs.take 塞进 json_encode —— 非法 UTF-8 每次都
  -- 让编码抛 "invalid type: byte array"（实测：88 个 ascii + 中文命令就复现）。
  if #value > 90 then value = text_util.clip(value, 90) end
  return value
end

--- 把日志尾段渲染成一段人和模型都能读的文字。
--- 非事件流（普通后台命令的输出）→ 当普通行取末尾 chars 字。
--- 返回 text, info（info.thinking / info.events / info.tools）。
function M.readable(path, opts)
  opts = type(opts) == "table" and opts or {}
  local chars = tonumber(opts.chars) or 2400
  local text, err = raw_tail(path, opts.bytes)
  if not text then return nil, err end
  local events, thinking, total = M.events(text)
  if #events == 0 then
    local lines = {}
    for line in text:gmatch("[^\r\n]+") do lines[#lines + 1] = line end
    local keep = tonumber(opts.lines) or 60
    local started = math.max(1, #lines - keep + 1)
    local body_lines = {}
    for index = started, #lines do body_lines[#body_lines + 1] = lines[index] end
    local body = table.concat(body_lines, "\n")
    if #body > chars then body = "…" .. text_util.tail(body, chars) end
    return body, { thinking = thinking, events = 0, tools = 0, json_lines = total }
  end
  local out = {}
  local buf = {}
  local tools = 0
  local function flush()
    if #buf == 0 then return end
    local joined = table.concat(buf):gsub("^%s+", ""):gsub("%s+$", "")
    if joined ~= "" then out[#out + 1] = joined end
    buf = {}
  end
  for _, ev in ipairs(events) do
    local kind = ev.ev
    if kind == "text" and type(ev.delta) == "string" then
      buf[#buf + 1] = ev.delta
    elseif kind == "tool.start" then
      flush()
      tools = tools + 1
      local hint = hint_of(ev.args)
      out[#out + 1] = ("[工具] %s%s"):format(tostring(ev.name or "?"), hint ~= "" and ("  " .. hint) or "")
    elseif kind == "tool.end" then
      if ev.ok == false then
        out[#out + 1] = ("  └ 失败%s"):format(ev.ms ~= nil and ("（" .. tostring(ev.ms) .. "ms）") or "")
      end
    elseif kind == "error" then
      flush()
      out[#out + 1] = "[错误] " .. tostring(ev.message or "错误")
    elseif kind == "turn.end" then
      flush()
      out[#out + 1] = ("── 一轮结束（%s 步 / %s 次工具）"):format(tostring(ev.steps or "?"), tostring(ev.tool_calls or "?"))
    elseif kind == "session.end" then
      flush()
      out[#out + 1] = "── 结束"
    end
  end
  flush()
  if #out == 0 and thinking > 0 then
    out[#out + 1] = ("（尾段只有思考 %d 条，还没有正文）"):format(thinking)
  end
  local body = table.concat(out, "\n")
  if #body > chars then body = "…" .. text_util.tail(body, chars) end
  return body, { thinking = thinking, events = #events, tools = tools, json_lines = total }
end

return M
