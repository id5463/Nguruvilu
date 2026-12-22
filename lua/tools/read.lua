-- 读一个文件，或它的一段。超长就明说截掉了多少：静默截断会让模型把半份内容当全部。
--
-- 不走 `host.fs.read_lines`：它按契约丢掉末尾没有换行的那一行，于是"文件最后一行"
-- 和"读到第 N 行却什么都没有"都会静默发生。整文件读再切，两种入口的答案才一致。

local M = {}

local LIMIT = 4000

-- 按字符算而不是按字节：按字节算，中文文件的长度要乘三，截断提示就报得离谱。
local function width(text)
  return utf8.len(text) or #text
end

-- 切在字符边界上：切进多字节序列会留下半个汉字，下一轮回给模型就是乱码。
local function prefix(text, limit)
  return text:sub(1, (utf8.offset(text, limit + 1) or (#text + 1)) - 1)
end

local function split(text)
  local lines, start = {}, 1
  while true do
    local at = text:find("\n", start, true)
    if not at then
      if start <= #text then
        lines[#lines + 1] = (text:sub(start):gsub("\r$", ""))
      end
      return lines
    end
    lines[#lines + 1] = (text:sub(start, at - 1):gsub("\r$", ""))
    start = at + 1
  end
end

-- 换行也算一个字符：拼回去之后 `used == total` 才等价于"全都显示了"。
local function total_width(lines)
  local sum = math.max(#lines - 1, 0)
  for index = 1, #lines do
    sum = sum + width(lines[index])
  end
  return sum
end

-- 整行整行地攒，续读的 `from=` 才能落在行号上；只有一行自己就超预算时才切在行内。
local function render(lines, budget)
  local parts, used = {}, 0
  for index = 1, #lines do
    local line = lines[index]
    local join = #parts > 0 and 1 or 0
    local size = width(line)
    if used + join + size > budget then
      if #parts == 0 then
        return prefix(line, budget), 1, budget, true
      end
      return table.concat(parts, "\n"), index - 1, used, false
    end
    parts[#parts + 1] = line
    used = used + join + size
  end
  return table.concat(parts, "\n"), #lines, used, false
end

local function tail(lines, first, shown, used, inside, more)
  if inside then
    local text = ("…截断了：第 %d 行本身有 %d 字符，只显示了前 %d 字符；这行剩下的 %d 字符 from 取不到，得用 bash 的 cut 切。")
      :format(first, width(lines[1]), used, width(lines[1]) - used)
    if #lines > 1 then
      text = text .. ("第 %d 行起还有 %d 行：from=%d。"):format(first + 1, #lines - 1, first + 1)
    end
    return text
  end
  local total = total_width(lines)
  if total > used then
    return ("…截断了：还有 %d 字符 / %d 行没显示（这段共 %d 字符 / %d 行）。用 from=%d 继续。")
      :format(total - used, #lines - shown, total, #lines, first + shown)
  end
  if more then
    return ("…count=%d 只要了这一段，第 %d 行起还有，用 from=%d 继续。"):format(more, first + shown, first + shown)
  end
end

-- 4000 是内容的预算，不含抬头和这行提示：提示本身必须写得出来，否则一个 3990
-- 字符的文件会因为加了几十字抬头就被判成"超长"。
local function compose(lines, first, header, more)
  local body, shown, used, inside = render(lines, LIMIT)
  local text = header .. body
  local extra = tail(lines, first, shown, used, inside, more)
  if extra then
    text = text .. "\n" .. extra
  end
  return text
end

local function bad(message)
  return { text = message, ok = false }
end

local function whole(path)
  -- 目录在这里以前报的是宿主那句 `拒绝访问。 (os error 5)`：模型会去查权限、猜
  -- 拼写，而真相是"你给的是一个目录"。宿主没有 `is_dir`，`list` 能列出行就是目录。
  if type(host.fs.list) == "function" then
    local listed, entries = pcall(host.fs.list, path)
    if listed and type(entries) == "table" then
      local count = #entries
      return nil, ("read: %s 是一个目录，不是文件（里面有 %d 项）。要看目录内容用 bash 的 ls；要读文件请把文件名一起给它。")
        :format(path, count)
    end
  end
  local text, err = host.fs.read(path)
  if not text then
    -- 不存在时先把"路径不存在"说在前面：宿主的 `os error 2` 是英文 Windows 原话
    -- （还是本地化的），模型从里面读不出"我拼错了"。原话仍然留在后面 ——
    -- 别的失败（太大、不是合法 UTF-8）里它才是唯一线索。
    if type(host.fs.exists) == "function" and not host.fs.exists(path) then
      return nil, ("read: %s 不存在。相对路径是相对进程当前目录的，绝对路径请给全。宿主原话：%s")
        :format(path, tostring(err))
    end
    return nil, ("read: 读不了 %s：%s"):format(path, tostring(err))
  end
  return split(text)
end

--- 读文件或一段。`from` 是 1-based，`count = 0` 读到尾。
function M.read(args)
  if type(args) ~= "table" then
    return bad("read: 参数必须是表 { path, from, count }")
  end
  local path = args.path
  if type(path) ~= "string" or path == "" then
    return bad("read: path 必须是非空字符串")
  end

  -- 图片文件走读图工具：`read` 走 UTF-8，在图片上会直接报"不是合法 UTF-8"。
  do
    local ext = tostring(path):lower():match("%.([a-z0-9]+)$")
    if ext == "png" or ext == "jpg" or ext == "jpeg" or ext == "gif" or ext == "webp" then
      local module = package.loaded["tools.image"]
      if type(module) ~= "table" then
        local ok, loaded = pcall(require, "tools.image")
        module = ok and type(loaded) == "table" and loaded or nil
      end
      if type(module) == "table" and type(module.read_image) == "function" then
        return module.read_image({ path = path, detail = args.detail })
      end
    end
  end

  local from = args.from == nil and 1 or tonumber(args.from)
  local count = args.count == nil and 0 or tonumber(args.count)
  -- 判的是"能不能当整数用"，不是"是不是整数"：`1/0`、`1e300` 都满足
  -- `x == math.floor(x)`，于是它们过了这道门，然后在下面 `%d` 上抛
  -- "number has no integer representation" —— 那是模型的一次参数写错，
  -- 不该变成一条看不懂的 tool_result 崩。math.tointeger 对 inf/nan/非整数
  -- 一律回 nil，正是这里要的。
  if not from or from < 1 or math.tointeger(from) == nil then
    return bad(("read: from 是 1-based 行号，%s 不是"):format(tostring(args.from)))
  end
  if not count or count < 0 or math.tointeger(count) == nil then
    return bad(("read: count 是非负整数（0 = 读到尾），%s 不是"):format(tostring(args.count)))
  end
  from, count = math.tointeger(from), math.tointeger(count)

  local all, err = whole(path)
  if not all then
    return bad(err)
  end
  if #all == 0 then
    return { text = ("%s：空文件。"):format(path), ok = true }
  end
  if from > #all then
    -- 越界不是失败（文件读到了，只是那儿没有内容）：ok 仍为 true，但要把可用范围
    -- 写出来 —— 只报"第 99 行起没有内容"时，模型还得回去猜文件到底有多少行，
    -- 而这种调用十次有九次是它把 from 写大了。`count` 的窗口也一并说清。
    return { text = ("%s：一共 %d 行，第 %d 行起没有内容（from 只能取 1~%d）。")
      :format(path, #all, from, #all), ok = true }
  end

  -- 窗口是不是被 `count` 切断了，只有这里知道；`render` 只看得见已经切好的那几行。
  local stop = count > 0 and math.min(from + count - 1, #all) or #all
  local window = {}
  for index = from, stop do
    window[#window + 1] = all[index]
  end
  local header = ("%s（第 %d 行起，这段 %d 行，全文 %d 行）\n"):format(path, from, #window, #all)
  return { text = compose(window, from, header, stop < #all and count or nil), ok = true }
end

return M
