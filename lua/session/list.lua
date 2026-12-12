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
    local lines = stem and not entry.is_dir
      and host.fs.read_lines(root .. "/" .. entry.name, 1, 40)
    local header = lines and header_of(lines)
    if header then
      local id = header.id or stem
      -- endpoint：这个对话是否由**另一个进程**（另一个端口）在服务。
      --
      -- 谁写这个文件？不需要内核知道。任何东西都可以写一份
      --   sessions/<id>/endpoint  内容是 "http://host:port/"
      -- 内核只做一件通用的事：文件在就把它带给界面。于是"一个对话一个进程"
      -- 在服务器上由 server-ops 包写、在桌面端由窗口启动器写，内核两边都不认识。
      local endpoint = nil
      local text = host.fs.read(root .. "/" .. id .. "/endpoint")
      if type(text) == "string" then
        local trimmed = text:gsub("%s+$", "")
        if trimmed:match("^https?://") then endpoint = trimmed end
      end
      sessions[#sessions + 1] = {
        id = id,
        title = title_of(lines),
        messages = entry.size > 0 and math.max(1, math.floor(entry.size / 320)) or 0,
        running = host.fs.exists(root .. "/" .. id .. ".lock"),
        updated_at = stamp(header.updated_at or header.created_at),
        endpoint = endpoint,
      }
    end
  end

  table.sort(sessions, function(a, b)
    if a.updated_at ~= b.updated_at then
      return a.updated_at > b.updated_at
    end
    return a.id > b.id
  end)
  return sessions
end

return M
