-- 工具输出溢出到文件：上下文里只留头、尾和一个指针。
--
-- # 为什么必须有这一层
--
-- 一条命令打出几 MB，那几 MB 不只占这一步的窗口：它写进历史，之后每一步请求都
-- 要把它重发一遍，按 token 计费。落盘之后上下文里只剩几千字符，模型想看细节
-- 自己去 `read` 那个文件——文件不会因为对话变长而变贵。
--
-- # 为什么标记格式和旧版逐字相同
--
-- `[full output: <路径>]` 是"这条结果还能找回来"的唯一凭据：旧版
-- `compaction.rs` 的 `spill::marker_of` 认它，压历史时把正文删掉也留住这一行。
-- 换一个写法，认标记的那一端就静默失效，被压掉的内容才是真的没了。
--
-- # 为什么判定阈值不是 head_chars
--
-- 溢出会把中间换成一段说明加一个指针。如果阈值就等于 head + tail，替换之后
-- 反而变长——读的人付了更多 token，只换来"内容不在眼前"。所以只有省得下
-- MIN_GAIN 才溢出。短输出原样返回，调用方不用分支。

local M = {}

M.MARKER = "[full output:"

-- 溢出之后至少要省下这么多字符，否则这一步只是把内容搬走又搬回来。
local MIN_GAIN = 512

-- 单个文件的上限。一条命令打出几 GB 不能把磁盘填满；超出就切断并写明切了。
local MAX_FILE_BYTES = 8 * 1024 * 1024

-- `tool_output` 缺字段时的兜底。和 `settings.lua` 的默认值同源，但这里不 require
-- 它：本模块要能在没有 settings 的场合（比如别的宿主）单独用。
--
-- `keep_recent` 不是溢出用的（溢出一次只看这一条文本，没有"最近几条"可言）：
-- 它是 `compact/prune.lua` 的约定 —— `prune.prune(messages, opts)` 的
-- `opts.keep_recent`，最近这么多条 tool 结果不剪。放在这里是因为"读 tool_output
-- 并补默认值"只该有一处：那个数现在由 `agent/loop` 自己再读一遍 settings 拿，
-- 两处各自兜底，迟早一边改了默认值另一边还是 8。`policy()` 把它一起报出来，
-- 调用方拿到的就是和 head/tail 同一份来源。
local DEFAULTS = { enabled = true, head_chars = 4000, tail_chars = 1000, keep_recent = 8 }

-- 同一个进程里的第几个文件。同一秒内连溢出几次，光靠时间戳会撞名。
local sequence = 0

-- 按字符算而不是按字节：中文输出按字节算时长度要乘三，阈值会提前三倍触发，
-- 而且"省了多少字符"报给模型的就是一个它无法对照的数字。
local function width(text)
  return utf8.len(text) or #text
end

-- 前 `limit` 个字符。切在字符边界上：切进多字节序列会留下半个汉字，模型读到
-- 的是乱码，而这个乱码还进了历史。
local function head_of(text, limit)
  if limit <= 0 then return "" end
  if utf8.len(text) == nil then
    -- 不是合法 UTF-8（二进制输出就是这种），按字节切比报错好：能看的部分还有用。
    return text:sub(1, limit)
  end
  local at = utf8.offset(text, limit + 1)
  if not at then return text end
  return text:sub(1, at - 1)
end

-- 后 `limit` 个字符。尾比头重要得多：错误信息、最后的统计行都在末尾。
local function tail_of(text, limit)
  if limit <= 0 then return "" end
  local total = utf8.len(text)
  if total == nil then
    return #text <= limit and text or text:sub(#text - limit + 1)
  end
  if total <= limit then return text end
  local at = utf8.offset(text, total - limit + 1)
  return text:sub(at)
end

-- 不切开一个 UTF-8 序列的最大字节位置。
local function byte_cut(text, limit)
  local cut = math.min(limit, #text)
  while cut > 0 do
    local byte = text:byte(cut + 1)
    if byte == nil or byte < 0x80 or byte > 0xBF then break end
    cut = cut - 1
  end
  return cut
end

-- 工具名要能当文件名：模型能看到的名字里出现 `../` 时，路径不能跟着出去。
local function safe(name)
  local cleaned = tostring(name or ""):gsub("[^%w_-]", "_")
  if cleaned == "" then return "tool" end
  return cleaned
end

-- 设置可能是检索函数、模块本身、或者一张表——装配点给的是哪种由它决定，
-- 这里不必知道。取不到就返回 nil，由调用方用 DEFAULTS。
local function getter(ctx)
  local settings = type(ctx) == "table" and ctx.settings or nil
  if settings == nil then
    settings = package.loaded["settings"]
  end
  if type(settings) == "function" then
    return function(key)
      local ok, value = pcall(settings, key)
      if ok then return value end
    end
  end
  if type(settings) == "table" and type(settings.read) == "function" then
    return function(key) return settings.read(key) end
  end
  if type(settings) == "table" then
    return function(key) return settings[key] end
  end
  return function() return nil end
end

--- 溢出策略。`enabled = false` 时调用方完全不该落盘。
function M.policy(ctx)
  local raw = getter(ctx)("tool_output")
  local source = type(raw) == "table" and raw or DEFAULTS
  local head = tonumber(source.head_chars) or DEFAULTS.head_chars
  local tail = tonumber(source.tail_chars) or DEFAULTS.tail_chars
  head, tail = math.max(0, math.floor(head)), math.max(0, math.floor(tail))
  -- `keep_recent` 用 math.tointeger：0 = 一条都不保，负数当 0（`compact/prune.lua`
  -- 的 `keep_recent` 也是这么钳的）；拿不到整数就退回兜底值，不把一个 nan 传给
  -- 剪枝那一步。
  local keep = math.tointeger(tonumber(source.keep_recent)) or DEFAULTS.keep_recent
  if keep < 0 then keep = 0 end
  return {
    enabled = source.enabled ~= false,
    head = head,
    tail = tail,
    keep_recent = keep,
    -- 判断题和切法用的是同一对数字：判定按"切完是否真的更短"来，不是另立一个
    -- 阈值，两个数一旦分家就会出现"该溢出却没溢出"或"溢出了反而更长"。
    floor = head + tail + MIN_GAIN,
  }
end

--- 溢出文件放哪。`$NGU_HOME/spill/`。
function M.dir()
  local home = host and host.home
  if type(home) ~= "string" or home == "" then
    return nil, "没有 home 目录"
  end
  -- 用 `/` 拼：Windows 的文件 API 两种都收，而 `/` 在日志和报错里原样可读。
  return home .. "/spill"
end

-- 文件名要能看出"哪个工具、什么时候、第几次"：事后翻目录时，时间戳和序号就是
-- 唯一的线索，而 `bash-...` 这样的顺序恰好也是它们进上下文的顺序。
local function path_for(tool, dir)
  local name = safe(tool)
  local stamp = os.date("%Y%m%d-%H%M%S")
  for _ = 1, 1000 do
    sequence = sequence + 1
    local candidate = ("%s/%s-%s-%d.txt"):format(dir, name, stamp, sequence)
    if not host.fs.exists(candidate) then
      return candidate
    end
  end
  return nil, "同一秒里溢出太多次，文件名用完了"
end

--- 指针那一行（前面带换行）。
function M.marker_line(path)
  return ("\n%s %s]"):format(M.MARKER, path)
end

--- 从一段文本里认出指针并取出路径。没有就是 nil。
function M.marker_of(text)
  if type(text) ~= "string" or text == "" then return nil end
  for line in (text .. "\n"):gmatch("(.-)\r?\n") do
    local trimmed = line:match("^%s*(.-)%s*$")
    if trimmed:sub(1, #M.MARKER) == M.MARKER then
      local path = trimmed:match("^%[full output:%s*(.-)%]$")
      if path and path ~= "" then return path end
      -- 少一个 `]` 也把路径认出来：宁可给一个可能不完整的路径，也不要假装没溢出。
      path = trimmed:sub(#M.MARKER + 1):match("^%s*(.-)%s*$")
      if path ~= "" then return path end
    end
  end
  return nil
end

--- 把人能读的大小写进说明行。
local function human(bytes)
  if bytes >= 1024 * 1024 then
    return ("%.1f MB"):format(bytes / 1048576)
  elseif bytes >= 1024 then
    return ("%.0f KB"):format(bytes / 1024)
  end
  return ("%d B"):format(bytes)
end

--- 头 + 说明 + 指针 + 尾。
---
--- 说明行必须在指针之前：模型先读到"中间省略了多少"才会去看指针，顺序反过来
--- 它会把指针当成内容的一部分，直接复述路径。
function M.fold(text, path, policy)
  local head = head_of(text, policy.head):gsub("\r$", "")
  local tail = tail_of(text, policy.tail):gsub("^\r?\n", "")
  local omitted = math.max(0, width(text) - width(head) - width(tail))
  return ("%s\n\n… 中间 %d 字符没有放进来（完整输出 %s，共 %d 字符）：需要细节就用 read 打开下面这个文件 …%s\n\n%s")
    :format(head, omitted, human(#text), width(text), M.marker_line(path), tail)
end

--- 把一段输出落盘，返回"该放进上下文的文本"和文件路径。
---
--- 第一个返回值永远是能直接用的文本：太短、被关掉、写盘失败都原样返回，调用方
--- 不需要分支。第二个返回值非 nil 才表示"真的溢出了"。
function M.spill(text, tool, ctx)
  if type(text) ~= "string" or text == "" then
    return text, nil
  end
  local policy = M.policy(ctx)
  if not policy.enabled then
    return text, nil
  end
  if width(text) <= policy.floor then
    return text, nil
  end
  local directory, dir_err = M.dir()
  if not directory then
    return text, nil, dir_err
  end

  -- 超上限的部分不写：`MAX_FILE_BYTES` 是一份文件的上限，不是这份输出的大小。
  local body = text
  if #body > MAX_FILE_BYTES then
    body = ("%s\n\n--- 输出在第 %s 处被切断：文件超过 %s 就不写了 ---\n")
      :format(body:sub(1, byte_cut(body, MAX_FILE_BYTES)), human(#body), human(MAX_FILE_BYTES))
  end

  local made, mkdir_err = host.fs.mkdirp(directory)
  if not made then
    return text, nil, mkdir_err
  end
  local path, name_err = path_for(tool, directory)
  if not path then
    return text, nil, name_err
  end
  local wrote, write_err = host.fs.write(path, body)
  if not wrote then
    -- 写不进去就当没溢出：原文还在调用方手里，一个指针换不来任何东西。
    return text, nil, write_err
  end
  return M.fold(text, path, policy), path
end

return M
