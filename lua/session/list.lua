-- 列会话：把 <home>/sessions 下的文件头读成一张清单。
--
-- 只解析清单要的那几处，不把整段历史读成消息：一个会话可以有七千多条消息，
-- 而列表页只问"有多少条、第一句说了什么"。

local M = {}

local TITLE_CHARS = 40

local function type_tag(line)
  return line:match('"type"%s*:%s*"([%w_]+)"')
end

local function decode(line)
  -- 与 `session.load` 同一条理由：解码失败是抛错，一个坏行不能让"列会话"整个打不开。
  local ok, value = pcall(host.json_decode, line)
  if not ok or type(value) ~= "table" then
    return nil
  end
  return value
end

-- 正文有两种存法：旧文件的裸字符串，和新形状的分片数组。
local function text_of(content)
  if type(content) == "string" then
    return content
  end
  if type(content) ~= "table" then
    return ""
  end
  local parts = {}
  for _, part in ipairs(content) do
    if type(part) == "string" then
      parts[#parts + 1] = part
    elseif type(part) == "table" and type(part.text) == "string" then
      parts[#parts + 1] = part.text
    end
  end
  return table.concat(parts, " ")
end

-- 有 type 就只认 "message"（header/injection/stats 都不是消息，将来新增的记录
-- 类型同理）；没有 type 的老文件退回到看 role。纯找 "role" 会被正文里转义过的
-- \"role\": 骗到。
local function count_messages(lines)
  local count = 0
  for _, line in ipairs(lines) do
    local tag = type_tag(line)
    if tag == "message" or (tag == nil and line:find('"role"%s*:%s*"')) then
      count = count + 1
    end
  end
  return count
end

-- 标题要能塞进一行，所以折叠空白；按字符截断而不是字节，中文一个占三字节，
-- 按字节切会切出半个字。
local function title_of(lines)
  for _, line in ipairs(lines) do
    if line:find('"role"%s*:%s*"user"') then
      local message = decode(line)
      if message and message.role == "user" then
        local text = text_of(message.content):gsub("%s+", " "):gsub("^%s*(.-)%s*$", "%1")
        if text ~= "" then
          local cut = utf8.offset(text, TITLE_CHARS + 1)
          return cut and text:sub(1, cut - 1) or text
        end
      end
    end
  end
  return ""
end

-- 排序是字符串比较，数字时间戳要换成和 header 同样的形状，否则数字全挤到清单
-- 一端（"1768…" < "2026…"）。毫秒要留：同一秒里的两条会排反。1e11 秒是公元
-- 5138 年，超过它就是毫秒。
local function stamp(value)
  if type(value) == "number" then
    local millis = value > 1e11
    local secs = math.floor(millis and value / 1000 or value)
    local frac = millis and math.floor(value % 1000) or 0
    return ("%s.%03dZ"):format(os.date("!%Y-%m-%dT%H:%M:%S", secs), frac)
  end
  return value and tostring(value) or ""
end

-- 取第一条 type=header 的行，不假定它就在第一行：被外部工具折过的文件里
-- header 前面可能多出空行。
local function header_of(lines)
  for _, line in ipairs(lines) do
    if type_tag(line) == "header" then
      return decode(line)
    end
  end
end

-- 这个会话自己点名的包列表；没有覆盖文件返回 nil。
local function session_packs(root, id)
  local ok, text = pcall(host.fs.read, root .. "/" .. id .. "/settings.json")
  if not ok or type(text) ~= "string" or text == "" then return nil end
  local decoded, value = pcall(host.json_decode, text)
  if not decoded or type(value) ~= "table" then return nil end
  if type(value.packs) ~= "table" then return nil end
  local out = {}
  for _, name in ipairs(value.packs) do out[#out + 1] = tostring(name) end
  return out
end
-- 标题/header 的缓存，键是文件名，值是上次读到的 (mtime, size) 与结果。
--
-- 清单每隔几秒重推一次，而"读 40 行 × 289 个文件"实测 0.09 秒（一次），
-- 每秒来一遍就是常驻 9% CPU —— 用户会直接感到卡。文件没变就别再读。
local cache = {}

-- 前 40 行里数真正的 message 行。用来把"只有 header 的空对话"挡在清单外：
-- 那种会话的 messages 估计值是 1（size>0），点进去却是 0 条 —— 用户报的
-- "对话丢失/切过去是空白"就是它们（12 个里查出来 6 个都是 0.2KB 的 header）。
local function count_messages(lines)
  local n = 0
  for _, line in ipairs(lines or {}) do
    local decoded = decode(line)
    if type(decoded) == "table"
      and (decoded.type == "message"
        or (decoded.type == nil and type(decoded.role) == "string")) then
      n = n + 1
    end
  end
  return n
end

-- running 由**触发**写：那个对话的进程在 session.start 时写 sessions/<id>.running、
-- session.end 时删掉（见 cli/run.lua）。这里只读状态 —— 不再探活/问 /api/status。
-- 进程被硬杀留下的旧标记靠 pid 判掉：host.proc.alive(pid) 为假就先删再说没在跑。
local function running_marker(root, id)
  if type(id) ~= "string" or id == "" then return false end
  local path = root .. "/" .. id .. ".running"
  if not host.fs.exists(path) then return false end
  local text = host.fs.read(path)
  local ok, info = pcall(host.json_decode, type(text) == "string" and text or "")
  if ok and type(info) == "table" and type(info.pid) == "number"
    and type(host.proc) == "table" and type(host.proc.alive) == "function" then
    local ok2, alive = pcall(host.proc.alive, info.pid)
    if ok2 and alive == false then
      pcall(host.fs.remove, path)
      return false
    end
  end
  return true
end


function M.list(home)
  local base = home or host.home
  if type(base) ~= "string" or base == "" then
    error("session.list: 没有 home 目录", 2)
  end

  local root = base .. "/sessions"
  local entries, list_err = host.fs.list(root)
  if not entries then
    if not host.fs.exists(root) then
      return {}
    end
    return nil, ("session.list: 读不了 %s：%s"):format(root, tostring(list_err))
  end

  local sessions = {}
  for _, entry in ipairs(entries) do
    local stem = entry.name:match("^(.+)%.jsonl$")
    -- 只读前 40 行：标题和 header 都在开头，而把整条会话读进来数行会让清单
    -- 慢到不可用（实测 189 个会话 76 MB，一次 1~6 秒）。消息数按文件大小估，
    -- 界面只需要一个量级，不需要精确值。
    --
    -- 但"每几秒重推一次"意味着这些读每秒都要来一遍。所以**文件没变就不读**：
    -- entry.mtime / entry.size 都没变时直接复用上次的标题，省掉 289 次开文件。
    local cached = cache[entry.name]
    local fresh = cached ~= nil and cached.mtime == entry.mtime and cached.size == entry.size
    local lines = nil
    local header = fresh and cached.header or nil
    local counted = fresh and cached.messages or nil
    if not fresh and stem and not entry.is_dir then
      lines = host.fs.read_lines(root .. "/" .. entry.name, 1, 40)
      header = lines and header_of(lines)
      counted = lines and count_messages(lines) or 0
    end
    if header and not fresh then
      cache[entry.name] = { mtime = entry.mtime, size = entry.size, header = header,
        title = title_of(lines), id = header.id or stem, messages = counted or 0 }
    end
    if fresh then
      lines = nil
    end
    -- 子代理的会话（header.delegate）不进人的对话清单：它们属于那个对话，
    -- 要看看它自己的日志（delegate 的 .log）。以前它们直接冒在列表里。
    if header and header.delegate ~= true then
      -- 只有 header 的会话（点了「新对话」还没说话）**要**留在清单里 —— 把它藏掉，
      -- 用户看到的就是"新对话根本没建出来，得重启才认得它"（整轮反馈）。
      -- 给它一个像样的标题，第一条消息一到 title 自然换成那句话。
      local count = counted or 0
      local id = header.id or stem
      local title = fresh and cached.title or title_of(lines)
      if count == 0 and (type(title) ~= "string" or title == "") then
        title = "（新对话 · 还没发消息）"
      end
      sessions[#sessions + 1] = {
        id = id,
        title = title,
        messages = count > 0 and math.max(count, math.floor((entry.size or 0) / 320)) or 0,
        empty = count == 0,
        -- 回合在不在跑：由那个对话的进程在 session.start/end 时写/删的标记决定
        -- （不是探活，也不是扫文件猜的）。
        running = running_marker(root, id),
        -- 排序按**文件最后写入时间**：那才是"最后回复的时间"。
        -- 以前用 header.updated_at，而 header 只在建会话时写一次，于是一条刚聊过的
        -- 会话会被排到很早的位置（用户说的"排序有问题"就是这个）。
        mtime = entry.mtime or 0,
        -- 这个对话自己点名的包（sessions/<id>/settings.json 的 packs）。
        -- 界面靠它决定"哪些包的 UI 该在这个对话显示" —— 包不用自己写会话 id。
        -- 没有覆盖文件时是 nil，表示"按全局"，界面这时不做过滤。
        packs = session_packs(root, id),
        updated_at = stamp(header.updated_at or header.created_at),
      }
    end
  end

  table.sort(sessions, function(a, b)
    -- 最后写入时间优先；同一秒内再按 id 兜底，保证两次读的顺序一样。
    if (a.mtime or 0) ~= (b.mtime or 0) then
      return (a.mtime or 0) > (b.mtime or 0)
    end
    return a.id > b.id
  end)
  return sessions
end

return M
