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

-- 文件"还是不是索引时的那一份"的判据。
--
-- 只用 mtime 不行：`host.fs.list` 给的是整秒，同一秒里连着 append 两次就分不出
-- 同一个值 —— 实测：索引刚建好、同一秒又追加一句，第二次 search 报 0 命中，
-- 而那句就在文件里。所以把 size 也编进同一个整数：长了一个字节就是另一个 key。
--
-- 列名仍叫 mtime（不改 schema）；老索引里存的是一串裸秒数（~1.7e9），和这里算出来
-- 的 key 对不上 → 读到时自然当"过期"重扫一遍。索引是派生物，重建一次就补回来了。
local SIZE_SHIFT = 2147483648 -- 2^31
local function fresh_key(entry)
  local mtime = math.max(0, math.floor(entry.mtime or 0))
  local size = math.max(0, math.floor(entry.size or 0))
  return mtime * SIZE_SHIFT + math.min(size, SIZE_SHIFT - 1)
end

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

-- 索引里存的是什么：`content`、`tool_calls`（name + arguments）和 `reasoning`。
-- reasoning 也得进：删掉"思考"就只能搜到模型说出来的话，而"我上次那段推理是怎么
-- 想的"正是要搜的地方（实测：只在 reasoning 里的词 0 命中，加进来就 1 命中）。
-- 被 compaction/prune 折掉的原文仍然搜得到：索引是按 JSONL 原文建的，折叠只发生在
-- `session.load` 的读出视图里。两条边界要写清楚：
--   * `.partial`（正在流的那段草稿）不进索引 —— 它还不是历史，收尾后才会落成消息；
--   * 索引自己不是真相，删掉它重扫一遍就补回来（见文件头）。
local function text_of(entry)
  local parts = type(entry.content) == "string" and { entry.content } or {}
  if type(entry.reasoning) == "string" and entry.reasoning ~= "" then
    parts[#parts + 1] = entry.reasoning
  end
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
      -- host.json_decode 出错是**抛**不是返回 nil：上面几行 pp-surface 里
      -- `session.load` 已经吃过一次（一行空行打死整段会话）。这里的后果更硬 ——
      -- 一个坏行让索引重建永远失败，于是**这个 home 下所有会话都搜不到**（实测）。
      -- 和 `session.load` 一样：丢这一行，剩下的照建。
      local ok, entry = pcall(host.json_decode, line)
      -- header / injection / stats 占文件行号但不是消息，idx 只数消息。
      if ok and type(entry) == "table" and entry.role then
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
      -- 比 key（mtime + size）而不是"索引过没有"：正在跑的会话会变长，只建一次就
      -- 永远搜不到新消息；而只比 mtime 会漏掉同一秒里的追加。
      local key = fresh_key(entry)
      if indexed[id] ~= key then
        index_file(handle, dir .. "/" .. entry.name, id)
        exec(handle, "INSERT OR REPLACE INTO files (session, mtime) VALUES (?, ?)", { id, key })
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

-- LIKE 能吞下的模式长度：SQLite 在约 50KB 上报 "LIKE or GLOB pattern too complex"，
-- 表现为整次 search 抛错（实测 49999 字节就炸，49998 还行）。把 needle 截到
-- 512 字节的 UTF-8 边界：超过它的搜索词谁也不会手打，真传进来也只是"前缀匹配"。
local NEEDLE_MAX = 512

-- 把 needle 裁成**合法 UTF-8**、非空、不超过 NEEDLE_MAX 字节。
--
-- 为什么必须裁 UTF-8：host.sq 把 Lua 字符串转成 &str，半个汉字（比如从一段被字节
-- 切过的日志里复制来的）会让 sqlite 那层报 "invalid utf-8 sequence" —— 一个错字
-- 就变成一次抛错（实测：search 抛 "error converting Lua string to &str"）。
-- 裁在字符边界上，宁可少搜几个字，也不让整次检索失败。
-- 把 `flat` 裁到 <= max 字节、且落在字符边界上的前缀。
--
-- **不能用 `utf8.len(s, 1, stop)` 当"stop 是边界吗"的判据**：Lua 5.5 里它在
-- "stop 落在多字节字符中间"时返回的是**已数到的完整字符数**（不是 nil）——
-- 实测 `utf8.len("汉", 1, 2)` == 1。于是原来那段 `while ... not utf8.len(...)`
-- 第一圈就退出、`sub(1, 512)` 直接切出 511 字节的**残缺 UTF-8**，把它拿去
-- `host.sq` 转 `&str` 整个 search 抛 "invalid utf-8"（171 个汉字的搜索词就中招）。
-- 判据只能是"`s:sub(1, stop)` 自己是不是合法 UTF-8"（`utf8.len` 无范围参数时
-- 遇坏字节返回 nil）。
local function trim_utf8(flat, max)
  if #flat <= max then
    if utf8.len(flat) then return flat end
    max = #flat
  end
  local stop = max
  while stop > 0 and utf8.len(flat:sub(1, stop)) == nil do
    stop = stop - 1
  end
  return flat:sub(1, stop)
end

local function clean_needle(text)
  local flat = tostring(text or ""):gsub("%s+", " "):gsub("^%s*(.-)%s*$", "%1")
  if flat == "" then return "" end
  return trim_utf8(flat, NEEDLE_MAX)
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
  local needle = clean_needle(text)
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
