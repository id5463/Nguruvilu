-- edit 工具：把唯一出现的一段文本换掉。
--
-- # 为什么必须唯一
--
-- "只换第一处"在 old 出现多次时是静默的错误：模型以为全改了，文件里还留着
-- 旧内容，而且没有任何一步会报错。所以 0 次和 N 次都拒绝，让调用方补上下文。

local M = {}

local function fail(text)
  return { ok = false, text = text }
end

--- needle 在 text 里出现几次，按不重叠的方式数（和替换本身一致）。
--- plain 查找：old 是文件原文，里面的 `%`、`.`、`(` 都按字面算。
local function occurrences(text, needle)
  local count, from = 0, 1
  while true do
    local _, stop = text:find(needle, from, true)
    if not stop then return count end
    count = count + 1
    from = stop + 1
  end
end

local function line_of(text, pos)
  local _, breaks = text:sub(1, pos - 1):gsub("\n", "")
  return breaks + 1
end

--- 把 text 的行尾统一成 crlf 指定的那一种。先折成 LF 再展开，已是 CRLF 的不会变
--- 成 CRCRLF。
local function endings(text, crlf)
  local body = text:gsub("\r\n", "\n")
  if crlf then return (body:gsub("\n", "\r\n")) end
  return body
end

-- 下面是"找不到 old 时给线索"用的工具。**它们不参与找到/找不到的判定**：
-- 判定仍然只认逐字比对，否则"宽容匹配"会把该报错的地方悄悄改掉文件。
-- 线索为什么重要：模型抄来的 old 常常只差缩进或行尾空白，而以前它只得到一句
-- "没有 old"，既不知道差在哪也不知道该改哪儿 —— 于是它只能把整段重新猜一遍。

local function lines_of(text)
  local out = {}
  for line in ((text:gsub("\r\n", "\n")) .. "\n"):gmatch("(.-)\n") do
    out[#out + 1] = line
  end
  -- 末尾那个空项是上面补的 `\n` 造出来的，不是文件里的一行。
  if out[#out] == "" then out[#out] = nil end
  return out
end

local function skel(line)
  return (line:gsub("^[ \t]+", ""):gsub("[ \t]+$", ""))
end

local function indent_of(line)
  return line:match("^[ \t]*") or ""
end

local function trail_of(line)
  return line:match("[ \t]*$") or ""
end

-- 一个窗口里每行"去掉首尾空白后"都对得上 → 差异只可能在缩进/行尾空白/换行上。
-- 行数不一致的窗口不比，省掉 O(n·m) 的假线索。
--
-- # 为什么有个上限
--
-- 这个函数是 O(文件行数 × old 行数)：模型把几百行整段贴进 old 而差了一处空白时，
-- 滑动找窗口要比较几十万次（20000 行文件 × 300 行 old = 6M 次 ≈ 135ms 实测，
-- 每 100 万次约 45ms）。这一步只是**失败之后找线索**：线索值 50ms，不值 2 秒的
-- 停顿，更不该让"没找到"看起来像卡死。
-- 上限按"比较次数的预算"写，而不是"old 最多 50 行"：后者会把最常见的场景一起
-- 挡掉（3000 行文件里贴 80 行 old 只差一处空白 —— 那正是最需要线索的时候），
-- 而次数是真正决定耗时的那个量。100 万次 ≈ 45ms，是能接受的线索预算。
--
-- 超上限的退路是**一条不需要对齐的提示**（old 几行、文件几行、乘积超了、把它缩到
-- 要改的那几行再调），不是沉默：**判定仍然只认逐字比对**，这里只是少给一行
-- "最接近第 N 行"的猜测，绝不能因为不做窗口对齐就让 ok 变宽或变窄。
local WINDOW_LIMIT = 1000000 -- 比较次数上限（= 文件行数 × old 行数）

local function window_at(file_lines, old_lines)
  local span = #old_lines
  if span == 0 or #file_lines < span then return nil end
  for at = 1, #file_lines - span + 1 do
    local ok = true
    for k = 1, span do
      if skel(file_lines[at + k - 1]) ~= skel(old_lines[k]) then
        ok = false
        break
      end
    end
    if ok then return at end
  end
  return nil
end

-- 共同前缀 + 共同后缀长度。够用来排"最像的那一行"，而这不需要 Levenshtein：
-- 模型要做的是改一处空白，不是做编辑距离的学术题。
local function alike(a, b)
  local limit = math.min(#a, #b)
  local head = 0
  while head < limit and a:byte(head + 1) == b:byte(head + 1) do head = head + 1 end
  local tail = 0
  while tail < limit - head and a:byte(#a - tail) == b:byte(#b - tail) do tail = tail + 1 end
  return head + tail
end

--- 找不到 old 时的线索：它在哪一行附近、差的是哪种空白。找不到线索返回 nil
--- （"附近"是猜的，没把握就不说 —— 一句错的行号比没有行号更糟）。
local function nearest(text, old, crlf)
  local file_lines, old_lines = lines_of(text), lines_of(old)
  if #old_lines == 0 or #file_lines == 0 then return nil end

  -- 窗口对齐是 O(文件行数 × old 行数)。超上限就跳过它（原因见 WINDOW_LIMIT 上面那段），
  -- 但仍要给一句有用的东西：说明"没逐字命中"这件事没变，只是不再猜行号。
  if #file_lines * #old_lines > WINDOW_LIMIT then
    local hint = ("old 有 %d 行、这份文件有 %d 行，乘积 %d 超过窗口对齐的上限 %d，所以不再找"
      .. "\"最接近第几行\"。把 old 缩到你真要改的那几行（带上下一两行上下文）再调，"
      .. "就能拿到行号/空白差异的线索 —— 逐字比对的判定不受影响，它本来就只认原文。")
      :format(#old_lines, #file_lines, #file_lines * #old_lines, WINDOW_LIMIT)
    if crlf and not old:find("\r", 1, true) then
      hint = hint .. "另外：文件是 CRLF 换行。"
    end
    return hint
  end

  local at = window_at(file_lines, old_lines)
  if at then
    local notes = {}
    for k = 1, #old_lines do
      local have, want = file_lines[at + k - 1], old_lines[k]
      if have ~= want then
        local where = at + k - 1
        local hi, wi = indent_of(have), indent_of(want)
        if hi ~= wi then
          notes[#notes + 1] = ("第 %d 行缩进不同：文件是 %q，old 是 %q"):format(where, hi, wi)
        end
        local ht, wt = trail_of(have), trail_of(want)
        if ht ~= wt then
          notes[#notes + 1] = ("第 %d 行行尾空白不同：文件是 %q，old 是 %q"):format(where, ht, wt)
        end
        if #notes == 0 then
          notes[#notes + 1] = ("第 %d 行的空白和 old 对不上"):format(where)
        end
        if #notes >= 3 then break end
      end
    end
    if #notes > 0 then
      return ("最接近的是第 %d 行起的一段（%d 行）：%s。"):format(at, #old_lines, table.concat(notes, "；"))
    end
  end

  -- 空白也不是：给"最像的那一行"，但要求长得像才算，否则不给行号。
  local want = old_lines[1]
  local best, score = nil, 0
  for index, line in ipairs(file_lines) do
    local got = alike(line, want)
    if got > score then best, score = index, got end
  end
  if best and score >= 3 and score * 2 >= #want then
    local have = file_lines[best]
    local tail = ("最接近的是第 %d 行：文件是 %q，old 的第一行是 %q。"):format(best, have, want)
    if crlf and not old:find("\r", 1, true) then
      tail = tail .. "文件是 CRLF 换行。"
    end
    return tail
  end
  if crlf and not old:find("\r", 1, true) then
    return "文件是 CRLF 换行，old 里没有 \\r（换行会自动折算，所以这不是原因，只是线索）。"
  end
  return nil
end

function M.run(args)
  -- 非表参数兜成空表而不是去索引它：注册表会把非表参数挡在门外，但包 / 脚本会
  -- 直接调这个函数（`tools.edit{...}`），而那时 `args.path` 会抛
  -- "attempt to index a number value" —— 一句对调用方毫无信息量的错。
  args = type(args) == "table" and args or {}
  local path = args.path
  local old = args.old
  local new = args.new

  if type(path) ~= "string" or path == "" then
    return fail("edit: 需要 path（非空字符串）")
  end
  if type(old) ~= "string" or old == "" then
    return fail("edit: 需要 old，且不能是空串——空串在任何位置都算匹配")
  end
  if type(new) ~= "string" then
    return fail('edit: 需要 new；只想删掉 old 就传空串 ""')
  end

  local text, read_err = host.fs.read(path)
  if not text then
    return fail(("edit: 读不了 %s：%s"):format(path, tostring(read_err)))
  end

  -- 行尾跟文件走：调用方抄来的 old / new 多半是 LF，而 Windows 上的文件是 CRLF。
  -- 不改就会一边"没找到"，一边把 LF 混进 CRLF 文件里。
  local crlf = text:find("\r\n", 1, true) ~= nil
  local needle = old
  local replacement = endings(new, crlf)
  local count = occurrences(text, needle)
  if count == 0 then
    needle = endings(old, crlf)
    count = occurrences(text, needle)
  end

  if count == 0 then
    -- 一句"没有 old"之外还要给线索：模型看不到文件全文，光靠这句话它只能重猜整段。
    local hint = nearest(text, old, crlf)
    return fail(("edit: %s 里没有 old。逐字比对：缩进、行尾空白、行尾是 CRLF 还是 LF 都算差别。%s")
      :format(path, hint and ("线索：" .. hint) or ""))
  end
  if count > 1 then
    return fail(("edit: %s 里 old 出现了 %d 次，不唯一，请给更多上下文"):format(path, count))
  end
  if needle == replacement then
    return { ok = true, text = ("edit: old 与 new 相同，%s 一个字没改"):format(path) }
  end

  local start, stop = text:find(needle, 1, true)
  local updated = text:sub(1, start - 1) .. replacement .. text:sub(stop + 1)
  local wrote, write_err = host.fs.write(path, updated)
  if not wrote then
    return fail(("edit: 写不了 %s：%s"):format(path, tostring(write_err)))
  end
  return {
    ok = true,
    text = ("edit: 替换了 1 处，%s 第 %d 行（%d → %d 字节）")
      :format(path, line_of(text, start), #text, #updated),
  }
end

M.def = {
  name = "edit",
  description = "把文件里唯一出现的一段 old 换成 new。old 不唯一时报错，请带上更多上下文。",
  schema = {
    type = "object",
    properties = {
      path = { type = "string", description = "要改的文件路径" },
      old = { type = "string", description = "原文，必须在文件里恰好出现一次" },
      new = { type = "string", description = "替换成什么；删掉 old 就传空串" },
    },
    required = { "path", "old", "new" },
  },
  handler = M.run,
}

-- 任务书里的写法是 `tools.edit{...}`；让模块自己可调用，注册表和直调只有一个形状。
return setmetatable(M, { __call = function(_, args) return M.run(args) end })
