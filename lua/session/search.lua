-- 跨会话检索：把"哪句话提到了这个词"变成一条能直接交给 `session.read` 的位置。
--
-- 索引是派生物，真相永远是 `sessions/*.jsonl`，所以这里只做"从文件补索引"：
-- 索引被删就重建，落后于文件就重扫。

local M = {}

local SNIPPET_CHARS, SNIPPET_LEAD = 200, 40
local LIMIT_DEFAULT, LIMIT_MAX = 20, 200
local BATCH = 400

local SCHEMA = "CREATE TABLE IF NOT EXISTS messages (session TEXT NOT NULL, idx INTEGER NOT NULL, role TEXT NOT NULL, text TEXT NOT NULL, PRIMARY KEY (session, idx))"
local FILES = "CREATE TABLE IF NOT EXISTS files (session TEXT PRIMARY KEY, mtime INTEGER NOT NULL)"

-- `host.sq` 出错是抛异常而不是返回 nil,err，这里补上"哪条语句坏了"再往上抛。
local function sq(method, handle, sql, params)
  local ok, result = pcall(method, handle, sql, params)
  if not ok then
    error("session.search: " .. sql:gsub("%s+", " ") .. " -> " .. tostring(result), 0)
  end
  return result
end

local function exec(handle, sql, params) return sq(host.sq.exec, handle, sql, params) end

local function query(handle, sql, params) return sq(host.sq.query, handle, sql, params) end

local function open(home)
  local made, why = host.fs.mkdirp(home)
  if not made then error("session.search: 建不了 " .. home .. ": " .. tostring(why), 2) end
  local handle, open_err = host.sq.open(home .. "/index.sqlite")
  if not handle then error("session.search: 打不开索引 " .. home .. ": " .. tostring(open_err), 2) end
  exec(handle, SCHEMA)
  exec(handle, FILES)
  return handle
end

-- 工具的 name/arguments 也算正文：找一条命令、一个路径时，命中点在参数里。
local function text_of(entry)
  local parts = type(entry.content) == "string" and { entry.content } or {}
  for _, tool in ipairs(entry.tool_calls or {}) do
    parts[#parts + 1] = tostring(tool.name or "") .. " " .. tostring(tool.arguments or "")
  end
  return table.concat(parts, "\n")
end

-- 分块读：有一条会话七千多条消息，整文件读进内存只为建一次索引不值。
local function index_file(handle, path, session)
  exec(handle, "DELETE FROM messages WHERE session = ?", { session })
  local ordinal, from = 0, 1
  while true do
    local lines, err = host.fs.read_lines(path, from, BATCH)
    if not lines then error("session.search: 读不了 " .. path .. ": " .. tostring(err), 0) end
    if #lines == 0 then return end
    for _, line in ipairs(lines) do
      local entry = host.json_decode(line)
      -- header / injection / stats 占文件行号但不是消息，idx 只数消息。
      if type(entry) == "table" and entry.role then
        ordinal = ordinal + 1
        exec(handle, "INSERT OR REPLACE INTO messages (session, idx, role, text) VALUES (?, ?, ?, ?)",
          { session, ordinal, tostring(entry.role), text_of(entry) })
      end
    end
    from = from + #lines
  end
end

local function sync(handle, dir)
  local entries, err = host.fs.list(dir)
  if not entries then
    if not host.fs.exists(dir) then return end
    error("session.search: 列不出 " .. dir .. ": " .. tostring(err), 0)
  end
  local indexed = {}
  for _, row in ipairs(query(handle, "SELECT session, mtime FROM files")) do
    indexed[row.session] = row.mtime
  end
  local present = {}
  for _, entry in ipairs(entries) do
    local id = not entry.is_dir and tostring(entry.name):match("^(.*)%.jsonl$")
    if id then
      present[id] = true
      -- 比 mtime 而不是"索引过没有"：正在跑的会话会变长，只建一次就永远搜不到新消息。
      if indexed[id] ~= entry.mtime then
        index_file(handle, dir .. "/" .. entry.name, id)
        exec(handle, "INSERT OR REPLACE INTO files (session, mtime) VALUES (?, ?)", { id, entry.mtime })
      end
    end
  end
  -- 删掉的会话要一起消失：结果指向一个打不开的 id，对模型就是死路。
  for id in pairs(indexed) do
    if not present[id] then
      exec(handle, "DELETE FROM messages WHERE session = ?", { id })
      exec(handle, "DELETE FROM files WHERE session = ?", { id })
    end
  end
end

-- 按字符截而不是按字节：一段中文按字节算只剩六十多个字，片段就没用了。
local function snippet(text, needle)
  local flat = text:gsub("%s+", " ")
  local at = flat:lower():find(needle:lower(), 1, true) or 1
  local from = utf8.offset(flat, -SNIPPET_LEAD, at) or 1
  local head = from > 1 and "…" or ""
  -- 省略号各占一个字符：不预先扣掉，片段就会比 200 多出两格。
  local stop = utf8.offset(flat, SNIPPET_CHARS - utf8.len(head) - 1, from)
  return head .. flat:sub(from, stop and stop - 1) .. (stop and "…" or "")
end

local function rows_of(handle, needle, options, limit)
  -- 不套 lower()：SQLite 的 LIKE 对 ASCII 本来就不分大小写，中文没有大小写。
  -- 查询里的 `%` 和 `_` 在 LIKE 里是通配符，必须是字面量。
  local sql = "SELECT session, idx, role, text FROM messages WHERE text LIKE ? ESCAPE '\\'"
  local params = { "%" .. needle:gsub("[\\%%_]", "\\%0") .. "%" }
  local scope = options.scope
  -- 空串是"不限会话"，不是"找 id 为空串的会话"——调用方到处拿 `scope or ""`。
  if type(scope) == "string" then scope = scope ~= "" and { scope } or nil end
  if type(scope) == "table" and #scope > 0 then
    local marks = {}
    for _, id in ipairs(scope) do
      marks[#marks + 1] = "?"
      params[#params + 1] = tostring(id)
    end
    sql = sql .. " AND session IN (" .. table.concat(marks, ", ") .. ")"
  end
  params[#params + 1] = limit
  -- 会话 id 以日期开头，字符串降序就是时间降序：新的先露面。
  return query(handle, sql .. " ORDER BY session DESC, idx ASC LIMIT ?", params)
end

function M.search(text, options)
  options = options or {}
  local needle = tostring(text or ""):gsub("%s+", " "):gsub("^%s*(.-)%s*$", "%1")
  if needle == "" then return {} end
  local limit = math.floor(tonumber(options.limit) or LIMIT_DEFAULT)
  limit = math.max(1, math.min(limit, LIMIT_MAX))

  local handle = open(host.home)
  local ok, rows = pcall(function()
    exec(handle, "BEGIN")
    sync(handle, host.home .. "/sessions")
    exec(handle, "COMMIT")
    return rows_of(handle, needle, options, limit)
  end)
  host.sq.close(handle)
  if not ok then error(rows, 0) end

  local out = {}
  for i, row in ipairs(rows) do
    out[i] = {
      session = row.session,
      idx = row.idx,
      role = row.role,
      snippet = snippet(row.text, needle),
    }
  end
  return out
end

return M
