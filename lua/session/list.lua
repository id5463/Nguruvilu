-- 列会话：把 <home>/sessions 下的文件头读成一张清单。
--
-- 只解析清单要的那几处，不把整段历史读成消息：一个会话可以有七千多条消息，
-- 而列表页只问"有多少条、第一句说了什么"。

local M = {}

local TITLE_CHARS = 40
-- 目录里一个大文件只读这么多行：标题和 header 都在开头。
local HEAD_LINES = 40
-- 不超过这个大小的会话整份读完、精确数条数；再大就只读头 HEAD_LINES 行，剩下按
-- 头部的平均行长估。实测 256KB 以下的 140 个会话全读比只读 40 行多 0.25s，
-- 而那 140 个占目录里的大多数 —— 换来的是"条数不再是个乱猜的量级"。
local EXACT_BYTES = 256 * 1024
-- 一个 .running 标记（以及它的会话文件、草稿）超过这么久没有任何写入就不再当真。
-- 为什么要这个上限：pid 会被系统复用，而只问 host.proc.alive(pid) 分不出"还是那个
-- 进程"和"pid 被别的进程拿到了"。实测真实 home 里有一个 2.5 天前的 .running 标记、
-- 它的 pid 至今 alive=true —— 列表会永远亮着绿灯。真的在跑的回合每一步都在往
-- jsonl 或 .partial 里写东西，6 小时没有任何写入不可能是真的在跑。
local STALE_SECS = 6 * 3600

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

-- 一条消息行的判据：有 type 就只认 "message"（header/injection/stats 都不是消息，
-- 将来新增的记录类型同理）；没有 type 的老文件退回到看 role。纯找 "role" 会被正文里
-- 转义过的 \"role\": 骗到 —— 同理，正文里的 \"type\":\"message\" 也匹配不到下面
-- 这几处字节。
--
-- 走字节查而不是 json_decode：两种办法在实测的 192 个会话、3169 行上给出同一个数
-- （0 处不一致），而解码/正则扫一遍要 0.58s，字节查只要 0.16s。
--
-- `count_messages` 与 `estimate_messages` 必须用同一条判据，否则"头 40 行的条数"
-- 和"总条数"会按不同规则数。
local function is_message_line(line)
  local at = line:find('"type":"', 1, true)
  if at then
    -- `"type":"` 共 8 字节，值从 at+8 起；`message` 7 字节，后面必须正好是收尾引号。
    -- 正文里转义过的 `\"type\":\"message\"` 匹配不到这几处，和下面 role 同理。
    return line:sub(at + 8, at + 14) == "message" and line:byte(at + 15) == 34
  end
  -- 没有 `"type":"` 连写的老文件（`"type": "message"` 带空格，或整个没有 type
  -- 字段的 v1 会话）走正则 / role 兜底，和 `session.load` 的 as_message 一致。
  local tag = type_tag(line)
  if tag ~= nil then
    return tag == "message"
  end
  return line:find('"role":"', 1, true) ~= nil or line:find('"role"%s*:%s*"') ~= nil
end

local function count_messages(lines)
  local count = 0
  for _, line in ipairs(lines or {}) do
    if is_message_line(line) then
      count = count + 1
    end
  end
  return count
end

-- 大文件：头 HEAD_LINES 行里 message 行的平均字节数 × 剩下的字节 ≈ 还有多少条。
--
-- 旧写法是 `max(头 40 行的条数, size/320)`：320 字节是拍出来的常数，而真实消息
-- 从 100 字节的短话到几十 KB 的 base64 都有，于是总计 16627 条的目录被估成 162264
-- （10 倍），192 个会话里 98 个误差超过 25%。用自己文件里的平均行长就不靠猜常数
-- （实测误差 >25% 的降到 39 个），代价只是已经读进内存的那 40 行。
local function estimate_messages(lines, size)
  local count, bytes, head_bytes = 0, 0, 0
  for _, line in ipairs(lines or {}) do
    head_bytes = head_bytes + #line + 1
    if is_message_line(line) then
      count = count + 1
      bytes = bytes + #line + 1
    end
  end
  -- 行数不足 HEAD_LINES 就是把整个文件读进来了：`count` 已经是精确值。
  if count == 0 or #lines < HEAD_LINES then
    return count
  end
  -- 一行消息再怎么短也有几百字节（字段名、id、type 都要写）；用 320 当地板，
  -- 免得头部是几条极短消息时把"还剩多少条"估成天量。
  local mean = math.max(bytes / count, 320)
  return count + math.max(0, math.floor(math.max(0, size - head_bytes) / mean))
end

-- 标题要能塞进一行，所以折叠空白；按字符截断而不是字节，中文一个占三字节，
-- 按字节切会切出半个字。
local function title_of(lines)
  for _, line in ipairs(lines or {}) do
    if line:find('"role":"user"', 1, true) or line:find('"role"%s*:%s*"user"') then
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
  for _, line in ipairs(lines or {}) do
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

-- running 由**触发**写：那个对话的进程在 session.start 时写 sessions/<id>.running、
-- session.end 时删掉（见 cli/run.lua）。这里只读状态 —— 不再探活/问 /api/status。
--
-- 两件事要分开判：
--   * 进程不在了（host.proc.alive(pid) 为假）→ 标记是硬杀留下的残迹，删掉、没在跑。
--     留下的 .partial 也是残迹：没有 .running 时谁也不认它（host/session_read.rs
--     同一条规则），留着只会让下一份同 id 的会话捡到一段过期草稿。
--   * 进程还在、但标记、会话文件、草稿都超过 STALE_SECS 没动过 → 那不是我们的
--     回合，是 pid 被复用后被别人拿到的号。不删（机器睡了一觉醒来还会继续写），
--     只是不当真。
--
-- 返回 (running, streaming)。`streaming` 表示 `.partial` 里有一段正在吐的正文 ——
-- 列表的 messages 把它算进去，和 `/api/sessions/<id>` 报的 total 一致（那边把
-- 草稿合成一条 streaming:true 的消息）。
local function live_state(root, marker, partial, session, now)
  local session_name = session and session.name or nil
  if not marker then return false, false end
  -- 三个时间戳全是老的：连标记文件都不用打开。
  local newest = math.max(marker.mtime or 0,
    (partial and partial.mtime) or 0, (session and session.mtime) or 0)
  if now - newest > STALE_SECS then
    return false, false
  end
  local path = root .. "/" .. marker.name
  local ok, info = pcall(host.json_decode, host.fs.read(path) or "")
  if not (ok and type(info) == "table") then
    -- 标记自己读不出来（空文件 / 半截 JSON）：证明不了是谁写的，当没在跑。
    pcall(host.fs.remove, path)
    if partial then pcall(host.fs.remove, root .. "/" .. partial.name) end
    return false, false
  end
  if type(info.pid) == "number" and type(host.proc) == "table"
    and type(host.proc.alive) == "function" then
    local ok2, alive = pcall(host.proc.alive, info.pid)
    if ok2 and alive == false then
      pcall(host.fs.remove, path)
      if partial then pcall(host.fs.remove, root .. "/" .. partial.name) end
      return false, false
    end
  end
  -- 草稿里 text 与 thinking 都空（`{}` 或只有空串）不算一条消息：和
  -- host/session_read.rs 的判据一致（那边 `!(said.is_empty() && thinking.is_empty())`
  -- 才合成一条 streaming:true 的消息）。只在 running 时读这份草稿 —— 没在跑时
  -- 它不该给清单贡献任何数。
  local said, thinking, turn = "", "", ""
  if partial then
    local ok3, draft = pcall(host.json_decode, host.fs.read(root .. "/" .. partial.name) or "")
    if ok3 and type(draft) == "table" then
      said = type(draft.text) == "string" and draft.text or ""
      thinking = type(draft.thinking) == "string" and draft.thinking or ""
      turn = type(draft.turn) == "string" and draft.turn or ""
    end
  end
  if said == "" and thinking == "" then
    return true, false, turn
  end
  -- 这一轮其实已经落盘了（最终 assistant 消息带着同一个 `turn`），只是收尾还没来
  -- 得及删草稿：和 host/session_read.rs 的 `finished` 集合同一条规则 —— 否则列表会
  -- 多报一条，而 `/api/sessions/<id>` 已经不多报。
  --
  -- 只读文件末尾 8KB 找那个 turn：session.append 落盘走 serde_json 的字母序键，
  -- `turn` 排在最后，所以它就在行的末尾（再长的消息也在尾窗里）。turn 里带引号或
  -- 反斜线的（不是本内核生成的形状）不做这个判定，宁可多报一条也不少报一条。
  if turn ~= "" and not turn:find('[\\"]') and session_name then
    local tail = host.fs.read_tail(root .. "/" .. session_name, 8192)
    if type(tail) == "string" and tail:find('"turn":"' .. turn .. '"', 1, true) then
      return true, false, turn
    end
  end
  return true, true, turn
end

--- 列会话，最近写入的在前。
---
--- 每一行除了清单要的字段，还带上：
---   running  这个对话的回合正在跑（.running 标记可信）
---   streaming 正在流式吐的草稿存在（只在 running 时出现；messages 已把它 +1）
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

  -- 一次列目录就把旁证收齐：.running / .partial / 会话目录（packs 覆盖文件只在
  -- 目录真的存在时才可能有）。这些都不再单独 stat，多喊一次 fs 就多一次开文件。
  local markers, partials, dirs = {}, {}, {}
  for _, entry in ipairs(entries) do
    if not entry.is_dir then
      local rid = entry.name:match("^(.+)%.running$")
      if rid then
        markers[rid] = entry
      else
        rid = entry.name:match("^(.+)%.partial$")
        if rid then partials[rid] = entry end
      end
    end
    if entry.is_dir then dirs[entry.name] = true end
  end

  local now = os.time()
  local sessions = {}
  for _, entry in ipairs(entries) do
    local stem = entry.name:match("^(.+)%.jsonl$")
    -- 标题和 header 都在开头，所以只读前 40 行就够了 —— 但"每几秒重推一次"意味着
    -- 这些读每秒都要来一遍，所以**文件没变就不读**：entry.mtime / entry.size 都没变
    -- 时直接复用上次的结果，省掉两三百次开文件。
    --
    -- 条数：256KB 以下的会话整份读完精确数（占目录大多数，多花 0.25s）；
    -- 更大的只读头 40 行，剩下按头部平均行长估 —— 旧写法拿 size/320 硬猜，
    -- 16627 条的目录被估成 162264 条。
    local cached = cache[entry.name]
    local fresh = cached ~= nil and cached.mtime == entry.mtime and cached.size == entry.size
    local lines = nil
    local header = fresh and cached.header or nil
    local counted = fresh and cached.messages or nil
    local exact = fresh and cached.exact or nil
    if not fresh and stem and not entry.is_dir then
      local size = entry.size or 0
      -- 读不出来（文件在列目录之后被删/正在被外部工具改）就当它不存在：
      -- 一次坏的读不该让整份清单挂掉（旧写法在这里直接把 header 丢了）。
      if size <= EXACT_BYTES then
        lines = host.fs.read_lines(root .. "/" .. entry.name, 1, 0)
        exact = true
      else
        lines = host.fs.read_lines(root .. "/" .. entry.name, 1, HEAD_LINES)
        exact = lines ~= nil and #lines < HEAD_LINES
      end
      if lines then
        header = header_of(lines)
        counted = exact and count_messages(lines) or estimate_messages(lines, size)
      end
    end
    if header and not fresh then
      cache[entry.name] = { mtime = entry.mtime, size = entry.size, header = header,
        title = title_of(lines), id = header.id or stem, messages = counted or 0,
        exact = exact or false }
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
      -- 回合在不在跑：由那个对话的进程在 session.start/end 时写/删的标记决定
      -- （不是探活，也不是扫文件猜的）。见 live_state 里那两条可信度判定。
      -- 标记/草稿按文件名找（`<会话文件的名字>.running`），不是按 header 里的 id：
      -- 外部工具改过 header 的 id 时两者会不同，而写标记的那一方拿的是文件名。
      local running, streaming = live_state(root,
        markers[id] or markers[stem], partials[id] or partials[stem], entry, now)
      sessions[#sessions + 1] = {
        id = id,
        title = title,
        -- 正在流的那段草稿也算一条：`/api/sessions/<id>` 把草稿合成一条
        -- streaming:true 的消息，两边报的数才对得上（旧写法在流式时差一条）。
        messages = count + (streaming and 1 or 0),
        empty = count == 0 and not streaming,
        running = running,
        streaming = streaming or nil,
        -- 排序按**文件最后写入时间**：那才是"最后回复的时间"。
        -- 以前用 header.updated_at，而 header 只在建会话时写一次，于是一条刚聊过的
        -- 会话会被排到很早的位置（用户说的"排序有问题"就是这个）。
        mtime = entry.mtime or 0,
        -- 这个对话自己点名的包（sessions/<id>/settings.json 的 packs）。
        -- 界面靠它决定"哪些包的 UI 该在这个对话显示" —— 包不用自己写会话 id。
        -- 没有覆盖文件时是 nil，表示"按全局"，界面这时不做过滤。
        -- 目录都不存在（151 个会话目录都没建）就一次 fs.read 都不发。
        packs = dirs[id] and session_packs(root, id) or nil,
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
