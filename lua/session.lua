-- 会话：契约 5.3 的六个函数，全部在一张表上。
--
-- # 为什么这一层要存在
--
-- 具体动作按职责拆在 `session/` 下的五个文件里（建、追加、切片读、列、搜），
-- 调用方只认 `require "session"` 这一张表：包要替换"怎么读会话"时替换一处就够。
-- 这里 require 的是自己的一部分，不是兄弟模块。
--
-- # `load` 为什么在这里
--
-- 其余五个动作各自有文件，`load` 没有。而 `append` 的前提正是"`session.messages`
-- 是 `load` 拿到的完整历史"——它不在，工具结果能不能插回原位就无从判断。
--
-- # 为什么 `read` 在这一层被改写
--
-- `session/read.lua` 的 `idx` 是"文件行号减 header"，`session/search.lua` 的 `idx`
-- 是消息序号。中间夹着 injection/stats 行，两者会越差越远：实测一条会话的第
-- 9000 条消息差了 4427 位。契约说 search 给位置、read 读那个位置，所以这里统一
-- 成消息序号——和 `list` 报的条数、`search` 报的 `idx` 同一套坐标。
--
-- # 依赖
--
-- 只用 `host.fs`、`host.json_decode`。没有 `host.json_decode` 一个函数都跑不了：
-- JSONL 的每一行都得解码。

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

local new_ = require "session.new"
local append_ = require "session.append"
local read_ = require "session.read"
local list_ = require "session.list"
local search_ = require "session.search"

local DEFAULT_COUNT = 20
local DEFAULT_RADIUS = 3

-- 这些行是证据，不是历史：注入记录说明模型被喂了什么，用量行是账本。重放它们
-- 会让模型重新看见一段早已过期的注入文本。
local NOT_HISTORY = {
  injection = true,
  stats = true,
  compaction = true,
  packs = true,
}

-- id 要拼进路径。不拦分隔符，`load` 就变成了"读任意文件"。
local function path_of(id, who)
  local home = host.home
  if type(home) ~= "string" or home == "" then
    error(who .. ": 没有 home 目录，宿主没给 host.home", 3)
  end
  if type(id) ~= "string" or id == "" then
    error(who .. ": 会话 id 必须是非空字符串", 3)
  end
  if id:find("[/\\]") or id:find("%.%.") then
    error(("%s: 会话 id 里有路径成分：%q"):format(who, id), 3)
  end
  return home .. "/sessions/" .. id .. ".jsonl"
end

-- 一条消息本体不带 `type`（那是落盘用的标记，见 `session.append`），读回来时擦掉，
-- 免得下游把一条消息和一条记录混为一谈。
local function as_message(record)
  if type(record.role) ~= "string" then
    return nil
  end
  if record.type ~= nil and record.type ~= "message" then
    return nil
  end
  record.type = nil
  return record
end

-- 丢行不能只是少一条：调用方（和人）得能看出这个文件被改过。`host.log` 宿主还没装，
-- 所以不能只写日志，返回值里那份才是能读到的那份。
local function note(dropped, number, why)
  dropped[#dropped + 1] = { line = number, why = why }
  if host.log then
    host.log { level = "warn", text = ("session.load: 第 %d 行丢了：%s"):format(number, why) }
  end
end

--- 读一个会话的完整历史。
---
--- 丢行而不是抛错：一整段对话不该因为外部工具改坏一行就读不出来。丢了几行会出现在
--- 返回值的 `dropped` 上，沉默不是这里的选项。
function M.load(id)
  local path = path_of(id, "session.load")
  if not host.fs.exists(path) then
    error(("session.load: 没有会话 %s"):format(id), 2)
  end

  local lines, read_err = host.fs.read_lines(path, 1, 0)
  if not lines then
    error(("session.load: 读不了 %s：%s"):format(path, tostring(read_err)), 2)
  end

  local header
  local messages = {}
  local records = {}
  local dropped = {}
  for number = 1, #lines do
    -- host.json_decode 出错时是**抛**，不是返回 nil,"err" —— 所以必须 pcall。
    -- 不加这一层，文件里只要有一行是空的或被改坏，整段会话就读不出来，
    -- 而"丢行而不是抛错"正是这个函数存在的理由（实测被一行空行打死过）。
    local ok, record = pcall(host.json_decode, lines[number])
    if not ok then
      note(dropped, number, "这一行解不开：" .. tostring(record))
    elseif type(record) ~= "table" then
      note(dropped, number, "不是 JSON 对象")
    elseif record.type == "header" then
      header = header or record
    elseif record.type == "compaction" or record.type == "prune" then
      -- 压缩/剪枝记录不是历史，但加载时要按它们折叠。收着，读完一起按文件顺序重放。
      records[#records + 1] = record
    elseif NOT_HISTORY[record.type] then
      -- 证据行跳过，不计数：它们本来就不在历史里。
    else
      local message = as_message(record)
      if message then
        messages[#messages + 1] = message
      else
        note(dropped, number, "既不是消息也不是已知的记录类型")
      end
    end
  end

  -- 重放压缩记录：原始消息一条不删，只是按记录折叠成"模型当时看到的视图"。
  -- 对不上的记录会被跳过并记进 drift —— 宁可历史长一点，绝不误删。
  local drift = {}
  if #records > 0 then
    local folder = package.loaded["compact.record"]
    if type(folder) == "table" and type(folder.replay) == "function" then
      local folded
      folded, drift = folder.replay(messages, records)
      messages = folded
    else
      drift[1] = (#records) .. " 条压缩记录没被重放：compact.record 没加载"
    end
  end

  if not header then
    error(("session.load: %s 没有 header 行，不是会话文件"):format(path), 2)
  end

  header.type = nil
  header.id = header.id or id
  header.updated_at = header.updated_at or header.created_at
  header.messages = messages
    -- 回合在不在跑由那个对话自己的进程答（不写锁文件了）。
  header.running = false
  if #dropped > 0 then
    header.dropped = dropped
  end
  if #drift > 0 then
    header.drift = drift
    for _, one in ipairs(drift) do
      if host.log then host.log { level = "warn", text = "[session " .. header.id .. "] " .. one } end
    end
  end
  return header
end

--- 往会话文件追加一条压缩记录。
---
--- 和消息一样是 append-only：原始消息永远留着，记录只是告诉加载器"这一段被压过"。
function M.append_compaction(id, entry)
  local path = path_of(id, "session.append_compaction")
  if type(entry) ~= "table" then return nil, "压缩记录必须是表" end
  entry.type = "compaction"

  local body, encode_err = host.json_encode(entry)
  if not body then return nil, ("压缩记录编码失败：%s"):format(tostring(encode_err)) end

  if type(host.fs.append) == "function" then
    local wrote, append_err = host.fs.append(path, body .. "\n")
    if not wrote then return nil, ("压缩记录写不进去：%s"):format(tostring(append_err)) end
    return true
  end
  -- 宿主没装 append 时退回"整读整写"，至少不会静默丢掉这条记录。
  local existing = host.fs.read(path)
  if type(existing) ~= "string" then existing = "" end
  local wrote, write_err = host.fs.write(path, existing .. body .. "\n")
  if not wrote then return nil, ("压缩记录写不进去：%s"):format(tostring(write_err)) end
  return true
end

--- 往会话文件追加一条剪枝记录。
---
--- append-only：原始消息一条不删，记录只是告诉加载器"这几条 tool 回显被剪过"；
--- 加载时按锚折叠成剪后的视图，于是重载/新进程不再重剪（否则每次启动又从头剪一遍）。
function M.append_prune(id, entry)
  local path = path_of(id, "session.append_prune")
  if type(entry) ~= "table" then return nil, "剪枝记录必须是表" end
  entry.type = "prune"

  local body, encode_err = host.json_encode(entry)
  if not body then return nil, ("剪枝记录编码失败：%s"):format(tostring(encode_err)) end

  if type(host.fs.append) == "function" then
    local wrote, append_err = host.fs.append(path, body .. "\n")
    if not wrote then return nil, ("剪枝记录写不进去：%s"):format(tostring(append_err)) end
    return true
  end
  local existing = host.fs.read(path)
  if type(existing) ~= "string" then existing = "" end
  local wrote, write_err = host.fs.write(path, existing .. body .. "\n")
  if not wrote then return nil, ("剪枝记录写不进去：%s"):format(tostring(write_err)) end
  return true
end

-- 一行是不是消息。规则和 `session/list.lua` 数消息时用的一样，否则列表的条数和
-- 这里的序号在缺少 `type` 的老文件上会差一条。转义过的 \"role\": 不会被匹配到。
local function is_message_line(line)
  local tag = line:match('"type"%s*:%s*"([%w_]+)"')
  if tag ~= nil then
    return tag == "message"
  end
  return line:find('"role"%s*:%s*"') ~= nil
end

-- 消息序号 → 文件行号。不解码：只为了知道哪些行是消息，为此把上万行全部解码是白烧。
--
-- `offset` 是 `session/read.lua` 自己那套坐标的起点（header 占一行时是 1）。它把
-- `from` 当"消息区第几行"再加 offset，所以这里必须把文件行号换算回去再交给它。
local function line_map(path)
  local lines, read_err = host.fs.read_lines(path, 1, 0)
  if not lines then
    error(("session.read: 读不了 %s：%s"):format(path, tostring(read_err)), 0)
  end
  local first = lines[1] and host.json_decode(lines[1])
  local map = {
    total = 0,
    offset = (type(first) == "table" and first.type == "header") and 1 or 0,
    line_of = {},
    ordinal_of = {},
  }
  for number = 1, #lines do
    if is_message_line(lines[number]) then
      map.total = map.total + 1
      map.line_of[map.total] = number
      map.ordinal_of[number] = map.total
    end
  end
  return map
end

-- 把 read.lua 给的窗口换成消息序号，顺手丢掉窗口里的非消息行。
-- grep 模式的命中行不带 `line`，用它的 `idx` 加 offset 还原。
local function relabel(rows, map)
  local kept = {}
  for _, row in ipairs(rows) do
    local line = row.line or (row.idx + map.offset)
    local ordinal = map.ordinal_of[line]
    if ordinal then
      row.idx = ordinal
      row.line = line
      kept[#kept + 1] = row
    end
  end
  return kept
end

-- `around` 认消息 id，也认 tool_call_id：模型手里的常常是后者。
local function ordinal_of_id(path, wanted)
  local lines = host.fs.read_lines(path, 1, 0)
  if not lines then
    error(("session.read: 读不了 %s"):format(path), 0)
  end
  local ordinal = 0
  for number = 1, #lines do
    if is_message_line(lines[number]) then
      ordinal = ordinal + 1
      local record = host.json_decode(lines[number])
      if type(record) == "table"
        and (record.id == wanted or record.tool_call_id == wanted) then
        return ordinal
      end
    end
  end
end

local function ordinal_window(opts, map, path)
  if opts.around ~= nil then
    local radius = opts.radius == nil
    and (tonumber(setting("session_open_radius", DEFAULT_RADIUS)) or DEFAULT_RADIUS)
    or tonumber(opts.radius)
    if not radius or radius < 0 then
      error("session.read: radius 必须是非负数", 2)
    end
    local center = opts.around
    if type(center) ~= "number" then
      center = ordinal_of_id(path, center)
      if not center then
        error(("session.read: 找不到消息 %s"):format(tostring(opts.around)), 2)
      end
    end
    center = math.floor(center + 0.5)
    if center < 1 or center > map.total then
      error(("session.read: around=%d 超出 1..%d"):format(center, map.total), 2)
    end
    return math.max(1, center - radius), math.min(center + radius, map.total)
  end

  local from = opts.from == nil and 1 or tonumber(opts.from)
  if not from or from < 1 then
    error("session.read: from 是 1-based", 2)
  end
  local take = opts.count == nil
    and (tonumber(setting("session_list_count", DEFAULT_COUNT)) or DEFAULT_COUNT)
    or tonumber(opts.count)
  if not take or take < 0 then
    error("session.read: count 必须是非负数", 2)
  end
  -- `count = 0` 和 `host.fs.read_lines` 同义（读到尾），不是"一条都不要"。
  if take == 0 then
    take = map.total
  end
  return from, math.min(from + take - 1, map.total)
end

--- 读一个会话的一段，坐标是消息序号（1-based，不含 header 与非消息记录）。
---
--- `grep` 优先于 `around`，`around` 优先于 `from/count`。
function M.read(id, opts)
  if opts ~= nil and type(opts) ~= "table" then
    error("session.read: 第二个参数必须是表", 2)
  end
  opts = opts or {}
  local path = path_of(id, "session.read")
  if not host.fs.exists(path) then
    error(("session.read: 没有会话 %s"):format(id), 2)
  end
  local map = line_map(path)

  if opts.grep ~= nil then
    local needle = tostring(opts.grep)
    if needle == "" then
      error("session.read: grep 不能是空串", 2)
    end
    local found = read_.read(id, opts)
    -- 命中不连续，`from` 报 0：调用方看每条自己的 `idx`，而不是猜一个连续起点。
    return { id = id, total = map.total, from = 0, messages = relabel(found.messages, map) }
  end

  local lo, hi = ordinal_window(opts, map, path)
  local messages = {}
  if lo <= map.total and hi >= lo then
    -- read.lua 的 `from` 是"消息区第几行"，要按它自己的起点换算。
    local from_line = map.line_of[lo]
    local span = map.line_of[hi] - from_line + 1
    local got = read_.read(id, { from = from_line - map.offset, count = span })
    messages = relabel(got.messages, map)
  end
  return { id = id, total = map.total, from = lo, messages = messages }
end

--- 开一个新会话。`opts` 是 `{ model, cwd }`，`model` 必填。
function M.new(opts)
  return new_.new(opts)
end

--- 追加一批消息；tool 结果按 `tool_call_id` 插回发起它的 assistant 后面。
function M.append(session, messages)
  return append_.append(session, messages)
end

--- 列会话，最近更新的在前。
function M.list()
  return list_.list(host.home)
end

--- 跨会话检索，只回位置和 200 字内的片段，正文交给 `read` 再取。
function M.search(query, opts)
  return search_.search(query, opts)
end

return M
