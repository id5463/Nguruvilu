-- 切片读：从会话 JSONL 里取一段，而不是整段搬进上下文。
--
-- 三种模式共用一套坐标：`idx` 是去掉 header 之后 1-based 的消息序号，`line` 是
-- 文件里的真实行号。`from/count`、`grep`、`around` 都在这套坐标上说话。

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

local DEFAULT_COUNT = 20
local DEFAULT_RADIUS = 3

-- 不分块读：`read_lines` 每次都得从第 1 行数到 `from`，按块前进就是对同一个
-- 文件做 O(块数) 次全扫。一次读完的代价是几条会话的内存，比 O(n²) 便宜。
local function session_path(id)
  local home = host.home
  if type(home) ~= "string" or home == "" then
    error("session.read: 没有 home 目录", 3)
  end
  if type(id) ~= "string" or id == "" then
    error("session.read: 会话 id 必须是非空字符串", 3)
  end
  -- id 是拼进路径的：不拦分隔符，`read` 就变成了"读任意文件"。
  if id:find("[/\\]") or id:find("%.%.") then
    error(("session.read: 会话 id 里有路径成分：%q"):format(id), 3)
  end
  return home .. "/sessions/" .. id .. ".jsonl"
end

-- 坏行不跳过：跳过会让 `idx` 和调用方手里的行号静默错位，比直接报错更难查。
-- 半写行不会到这里，`host.fs.read_lines` 已经把最后一行不完整的丢掉了。
local function decode(path, text, number)
  local record, err = host.json_decode(text)
  if type(record) ~= "table" then
    error(("session.read: %s:%d 不是 JSON 对象：%s"):format(path, number, tostring(err)), 0)
  end
  return record
end

local function lines_at(path, at, count)
  local lines, err = host.fs.read_lines(path, at, count)
  if not lines then
    error(("session.read: 读不了 %s：%s"):format(path, tostring(err)), 0)
  end
  return lines
end

-- 老文件没有 header 行，所以"消息行 = 文件行 - ?"要现看第一行，不能硬编码。
local function header_lines(path)
  local first = lines_at(path, 1, 1)
  if #first == 0 then
    return 0
  end
  return decode(path, first[1], 1).type == "header" and 1 or 0
end

-- 只数行不解析：窗口读要一个 `total`，为此把上万行逐条解码是纯浪费。
local function total_of(path, offset)
  return math.max(#lines_at(path, 1, 0) - offset, 0)
end

-- 一趟读完；`step` 返回 true 就提前停。返回值是消息总数，grep 靠它报 `total`。
local function scan(path, offset, step)
  local lines = lines_at(path, 1, 0)
  for index = offset + 1, #lines do
    if step(index - offset, decode(path, lines[index], index)) then
      break
    end
  end
  return math.max(#lines - offset, 0)
end

local function window(path, offset, from, take)
  local lines = lines_at(path, from + offset, take)
  local rows = {}
  for index = 1, #lines do
    local number = from + offset + index - 1
    local record = decode(path, lines[index], number)
    record.idx = number - offset
    record.line = number
    rows[#rows + 1] = record
  end
  return rows
end

-- 整条记录一起搜，不只搜 `content`：工具输出在 `content`，注入在 `texts`，
-- 工具名在 `name`，而模型拿 "400" 去找的往往正是一次失败的工具调用。
local function contains(value, needle)
  local kind = type(value)
  if kind == "string" or kind == "number" then
    return tostring(value):find(needle, 1, true) ~= nil
  end
  if kind == "table" then
    for _, item in pairs(value) do
      if contains(item, needle) then
        return true
      end
    end
  end
  return false
end

local function read_grep(path, offset, id, needle, cap)
  local rows = {}
  local total = scan(path, offset, function(idx, record)
    if (not cap or #rows < cap) and contains(record, needle) then
      record.idx = idx
      rows[#rows + 1] = record
    end
    return false -- 命中够了也得走完：`total` 是整条会话的行数，截断它就报错了
  end)
  -- 命中不连续，`from` 报 0：调用方看每条自己的 `idx`，而不是猜一个连续起点。
  return { id = id, total = total, from = 0, messages = rows }
end

-- 消息 id 只在这里被翻成序号：`tool_call_id` 也算，因为模型手里的常常是它。
local function locate(path, offset, wanted)
  local found
  scan(path, offset, function(idx, record)
    if record.id == wanted or record.tool_call_id == wanted then
      found = idx
      return true
    end
    return false
  end)
  if not found then
    error(("session.read: 找不到消息 %s"):format(tostring(wanted)), 3)
  end
  return found
end

local function read_around(path, offset, id, opts, total)
  local radius = opts.radius == nil
    and (tonumber(setting("session_open_radius", DEFAULT_RADIUS)) or DEFAULT_RADIUS)
    or tonumber(opts.radius)
  if not radius or radius < 0 then
    error("session.read: radius 必须是非负数", 2)
  end
  local center = opts.around
  if type(center) ~= "number" then
    center = locate(path, offset, center)
  end
  center = math.floor(center + 0.5)
  if center < 1 or center > total then
    error(("session.read: around=%d 超出 1..%d"):format(center, total), 2)
  end
  local from = math.max(1, center - radius)
  local to = math.min(center + radius, total)
  return { id = id, total = total, from = from, messages = window(path, offset, from, to - from + 1) }
end

local function read_window(path, offset, id, opts, total)
  local from = opts.from == nil and 1 or tonumber(opts.from)
  local take = opts.count == nil
    and (tonumber(setting("session_list_count", DEFAULT_COUNT)) or DEFAULT_COUNT)
    or tonumber(opts.count)
  if not from or from < 1 then
    error("session.read: from 是 1-based", 2)
  end
  if not take or take < 0 then
    error("session.read: count 必须是非负数", 2)
  end
  -- `count = 0` 跟 `host.fs.read_lines` 同义（读到尾），所以不能当成"一条都不要"。
  if take == 0 and from <= total then
    take = total - from + 1
  end
  local rows = from > total and {} or window(path, offset, from, take)
  return { id = id, total = total, from = from, messages = rows }
end

-- grep 的 `count` 是"最多回几条"：0 沿用窗口模式的"不设上限"，与同一份参数
-- 表在两个模式里含义一致，免得调用方为换个模式就改一个数。
local function cap_of(opts)
  if opts.count == nil then
    return nil
  end
  local cap = tonumber(opts.count)
  if not cap or cap < 0 then
    error("session.read: count 必须是非负数", 3)
  end
  return cap ~= 0 and cap or nil
end

--- 读一个会话的一段。正在写的会话也能读：`host.fs.read_lines` 丢掉半行。
---
--- `opts.grep` 优先于 `opts.around`，`opts.around` 优先于 `opts.from/count`。
function M.read(id, opts)
  if opts ~= nil and type(opts) ~= "table" then
    error("session.read: 第二个参数必须是表", 2)
  end
  opts = opts or {}

  local path = session_path(id)
  if not host.fs.exists(path) then
    error(("session.read: 没有会话 %s"):format(id), 2)
  end

  local offset = header_lines(path)
  if opts.grep ~= nil then
    local needle = tostring(opts.grep)
    if needle == "" then
      error("session.read: grep 不能是空串", 2)
    end
    return read_grep(path, offset, id, needle, cap_of(opts))
  end

  local total = total_of(path, offset)
  if opts.around ~= nil then
    return read_around(path, offset, id, opts, total)
  end
  return read_window(path, offset, id, opts, total)
end

return M
