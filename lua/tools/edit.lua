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

function M.run(args)
  local path = args and args.path
  local old = args and args.old
  local new = args and args.new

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
    return fail(("edit: %s 里没有 old。逐字比对：缩进、行尾空白、行尾是 CRLF 还是 LF 都算差别")
      :format(path))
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
