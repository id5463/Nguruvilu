-- write 工具：整文件替换，返回"写了多少字节到哪个路径"。
--
-- # 为什么父目录由工具层建，而不是让 host.fs.write 顺手建
--
-- 宿主分不清调用方想写的是哪个目录，隐式建目录会让 mkdirp 的错误永远不触发；
-- 工具层知道这是一次模型请求，写进还不存在的目录是常态。

local M = {}

-- 参数错是模型的问题，应该带着原文回到下一轮；抛错只有一种情况——调用方传的
-- 不是一张表，那是循环自己的 bug，压成 ok=false 就永远没人发现。
local function fail(fmt, ...)
  return { ok = false, text = fmt:format(...) }
end

-- Windows 上两种分隔符都认：模型常把 `I:\a/b.txt` 混在一个参数里。
local function parent_of(path)
  local parent = path:match("^(.*)[/\\][^/\\]*$")
  if parent == "" then
    -- `\a.txt` 的父目录是根，削成空串会把文件落到进程目录去。
    return "/"
  end
  return parent
end

-- 目标是目录时，宿主给的是 `write(<path>): moving the temp file into place:
-- 拒绝访问。 (os error 5)` —— 模型读到的是一句"访问被拒绝"，于是它去怀疑权限、
-- 去猜路径拼写，而真相是"你把一个目录当成了文件"。宿主没有 `host.fs.is_dir`：
-- 能列出目录内容就是目录（`compat/claude.lua` 也是这么判的）。放在 mkdirp 之前：
-- 已经注定失败的写不该先去动磁盘。
local function is_dir(path)
  if type(host.fs.list) ~= "function" then return false end
  local ok, entries = pcall(host.fs.list, path)
  return ok and type(entries) == "table"
end

local function write(args)
  if type(args) ~= "table" then
    error(("write: 参数必须是一张表 {path, text}，收到 %s"):format(type(args)), 2)
  end

  local path = args.path
  if type(path) ~= "string" or path == "" then
    return fail("write: path 必须是非空字符串")
  end
  -- 以分隔符结尾是打错的目录名；交给宿主只会得到"没有文件名建临时文件"。
  if path:match("[/\\]$") then
    return fail("write: %q 以分隔符结尾，那是目录不是文件", path)
  end
  local text = args.text
  if type(text) ~= "string" then
    return fail("write: %q 的 text 必须是字符串，收到 %s", path, type(text))
  end

  local parent = parent_of(path)
  if is_dir(path) then
    -- 文件名是路径最后一段，用它把"你写的是目录"说得更像人话。
    local name = path:gsub("[/\\]+$", ""):match("[^/\\]+$") or path
    return fail("write: %s 是一个已经存在的目录（%s），不是文件。要写文件就给它一个文件名（例如 %s），要新建目录用 bash / 宿主 mkdir",
      name, path, path:gsub("[/\\]+$", "") .. "/<文件名>")
  end
  if parent then
    local ok, err = host.fs.mkdirp(parent)
    if not ok then
      return fail("%s", tostring(err))
    end
  end

  local ok, err = host.fs.write(path, text)
  if not ok then
    return fail("%s", tostring(err))
  end

  return { ok = true, text = ("已写 %d 字节到 %s"):format(#text, path) }
end

M.write = write
-- 和 `tools.edit` 的 `M.run` 同名：装配点按一种名字遍历工具文件时不会漏掉它。
M.run = write

-- 注册表要的形状就这几个字段，工具自己带着比让装配点抄一份 schema 可靠。
M.def = {
  name = "write",
  description = "写一个文件，整文件替换，父目录不存在就先建。返回写了多少字节到哪个路径。",
  schema = {
    type = "object",
    properties = {
      path = {
        type = "string",
        description = "文件路径：绝对（C:\\dir\\file 或 /c/dir/file）或相对工作目录",
      },
      text = { type = "string", description = "完整文件内容，覆盖原有内容" },
    },
    required = { "path", "text" },
  },
  handler = write,
}

-- 装配点如果把模块本身挂成 `tools.write`，`tools.write{...}` 也得能调；
-- 两种写法落在同一个函数上，不然会得到"attempt to call a table value"。
return setmetatable(M, { __call = function(_, args) return write(args) end })
