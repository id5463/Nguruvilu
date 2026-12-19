-- 清单读取：包目录里的 ngu.index.json → 一张填好默认值的表。
--
-- # 为什么缺字段不报错
--
-- 包比内核活得久：一个 0.1 写的包在 0.9 的内核上仍然应该能被列出来、能装。
-- 没有 versionId 就写 0.0.0，没有 license 就空着——那是作者漏写，不是用户手上
-- 这个目录能改好的错，所以这里只补默认值，不拒绝。
--
-- # 为什么字段名两种拼法都收
--
-- 文件里是 camelCase（`versionId`），这张表是 snake_case（`version`）。旧包里
-- 两种拼法都出现过，读的人不该因为一个下划线看见一片 nil。

local M = {}

-- 现名在前，旧名在后：磁盘上还有仍叫 dsh.index.json 的包。
local NAMES = { "ngu.index.json", "ds.index.json", "dsh.index.json" }

-- 包携带的内容文件字段，顺序即它们被报告的顺序。
--
-- 和 `pack.content` 的 SECTIONS 一一对应：这里列出来的每一项都有一个读取方。
-- 以前这里多一个 "search"（v1 的 search.json 残留：那年代包声明搜索插件、内核有
-- `search_web` 工具；v2 重建时那套没搬过来，字段却留下来变成"能写、会被读进清单表、
-- 没有任何人用"的死字段）。已删掉 —— 搜索能力要由包自己的插件/工具实现。
local CONTENT = { "soul", "models", "context", "mcp", "look", "injections" }

local FORMAT_VERSION = 1
local DEFAULT_VERSION = "0.0.0"
local DEFAULT_RANGE = ">=0.0.0"

local function slash(path) return (path:gsub("\\", "/")) end

-- 目录名兜底成包名：源码里的包目录就叫 packs/<name>，所以只在清单没写 name
-- 时才用它，写了的永远优先。
local function base(path)
  return slash(path):gsub("/+$", ""):match("([^/]+)$") or ""
end

-- 只认非空字符串：`"license": ""` 和没写这一行是同一件事，调用方不该看见两种。
local function text(...)
  for index = 1, select("#", ...) do
    local value = select(index, ...)
    if type(value) == "string" and value:match("%S") then
      return value
    end
  end
  return ""
end

local function integer(value, fallback)
  local number = tonumber(value)
  return (number and number == math.floor(number) and number >= 0)
    and math.tointeger(number) or fallback
end

-- 只带出写了的那几项：值为 nil 的键在编码和比较时都是噪音。
local function pick(out, value, keys)
  for _, key in ipairs(keys) do
    if text(value[key]) ~= "" then
      out[key] = value[key]
    end
  end
  return out
end

-- 技能和插件两种写法都有：`"skills": ["skills/foo"]` 一行，或者一个带 id 的对象。
-- 字符串形态的 id 取路径末段——写了路径的人不会再把名字重复一遍。
local function entry(value)
  if type(value) == "string" then
    return { id = base(value), source = value, license = "" }
  end
  if type(value) ~= "table" then
    return nil
  end
  -- 浅拷贝是为了留住未知字段（build / platforms / deps / sha256）：安装要用它们，
  -- 而这里不知道该忽略哪个。
  local out = {}
  for key, field in pairs(value) do out[key] = field end
  out.source = text(out.source)
  out.id = text(out.id, base(out.source))
  out.license = text(out.license)
  return out
end

-- 数组保持作者写的顺序：先写的先装。
local function entries(value)
  local out = {}
  for _, raw in ipairs(type(value) == "table" and value or {}) do
    local item = entry(raw)
    if item then
      out[#out + 1] = item
    end
  end
  return out
end

-- `"soul": "soul.md"` 和 `{"path": ..., "source": ...}` 两种写法都有，读的人只
-- 需要一种形状；没有 path 的引用等于没写。
local function content(value)
  if type(value) == "string" then value = { path = value } end
  if type(value) ~= "table" then return nil end
  local path = text(value.path, value.file)
  if path == "" then return nil end
  return pick({ path = path }, value, { "source", "sha256" })
end

local function ui(value)
  if type(value) ~= "table" then return nil end
  local out = {
    entry = text(value.entry, "index.html"),
    -- 不写 base 的包是覆盖层：覆盖层顶多不生效，不会毁掉它不拥有的那个页面。
    base = value.base == true,
    overlays = value.overlays ~= false,
    overlay_order = integer(value.overlayOrder or value.overlay_order, 0),
  }
  return pick(out, value, { "id", "title", "source", "sha256" })
end

-- 旧包把内核范围写成 `kernel`；没有范围接受一切，拒绝会让它们全装不上。
local function dependencies(value)
  value = type(value) == "table" and value or {}
  return { nguruvilu = text(value.nguruvilu, value.kernel, DEFAULT_RANGE) }
end

local function components(value)
  local out = {}
  for _, raw in ipairs(type(value) == "table" and value or {}) do
    if type(raw) == "table" then
      out[#out + 1] = {
        id = text(raw.id),
        kind = text(raw.kind),
        license = text(raw.license),
      }
    end
  end
  return out
end

local function locate(root)
  for _, name in ipairs(NAMES) do
    local path = root .. "/" .. name
    if host.fs.exists(path) then return path end
  end
end

local function parse(body)
  if type(body) ~= "string" or not body:match("%S") then return nil, "文件是空的" end
  -- 带 BOM 的文件 JSON 解码器不认，一个字节就能让整份清单读不了。
  body = body:gsub("^\239\187\191", "")
  -- pcall：host.json_decode 还没接上时接住"调用了 nil"，报成一句能读懂的话，
  -- 而不是让整个 `pack.list` 带着回溯炸掉。
  local ok, value, err = pcall(host.json_decode, body)
  if not ok then return nil, tostring(value) end
  if type(value) ~= "table" or value[1] ~= nil then return nil, err or "顶层不是对象" end
  return value
end

--- 读一个包目录的清单。
---
--- 目录里没有清单、或者清单读不出来，返回 `nil, 原因`：那是"这里不是一个包"，
--- 没有默认值可补。字段缺了则一律补默认值，永远返回一张表。
function M.manifest(dir)
  if type(dir) ~= "string" or not dir:match("%S") then return nil, "pack.manifest: 需要包目录" end

  local root = slash(dir):gsub("/+$", "")
  local path = locate(root)
  if not path then
    return nil, ("%s 里没有清单（%s）"):format(root, table.concat(NAMES, " / "))
  end

  local body, read_err = host.fs.read(path)
  if not body then return nil, ("读不了 %s：%s"):format(path, tostring(read_err)) end

  local raw, parse_err = parse(body)
  if not raw then return nil, ("%s 不是可读的清单：%s"):format(path, parse_err) end

  local out = {
    format_version = integer(raw.formatVersion or raw.format_version, FORMAT_VERSION),
    game = text(raw.game),
    name = text(raw.name, base(root)),
    description = text(raw.description),
    version = text(raw.versionId, raw.version, raw.version_id, DEFAULT_VERSION),
    license = text(raw.license),
    kernel_version = text(raw.kernelVersion, raw.kernel_version),
    dependencies = dependencies(raw.dependencies),
    skills = entries(raw.skills),
    plugins = entries(raw.plugins),
    components = components(raw.components),
    ui = ui(raw.ui),
  }
  for _, field in ipairs(CONTENT) do
    out[field] = content(raw[field])
  end
  return out
end

return M
