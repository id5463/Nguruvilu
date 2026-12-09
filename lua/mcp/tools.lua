-- MCP 工具注入：`tools/list` 变成内核的工具定义，`tools/call` 变成 `{text, ok}`。
--
-- # 为什么要加 `mcp__<server>__` 前缀
--
-- 一台服务器只保证工具名在它自己内部唯一，而工具表是所有服务器加内核共用的一张
-- 表；重名在注册表那里是直接报错。命名空间必须在这里加好，`call` 两种名字都认，
-- 调用方不必记得自己手里拿的是哪一种。

local M = {}

local PREFIX = "mcp__"

-- 注册表的上限是 64，超了它报错而不是截断，所以这里自己截。
local MAX_NAME = 64
local MAX_PAGES = 20

-- 客户端从 package.loaded / state 取而不是 require：装配点可能用包换掉客户端，
-- 焊死一份就等于换不掉。两条路拿到的都是"已经在那儿"的对象，不触发新的加载。
local function client()
  local module = package.loaded["mcp.client"]
  if type(module) == "table" and type(module.request) == "function" then return module end
  local state = package.loaded["state"]
  if type(state) == "table" and type(state.fetch) == "function" then
    local ok, live = pcall(state.fetch, "mcp.client")
    if ok and type(live) == "table" and type(live.request) == "function" then return live end
  end
end

-- 一切都是 `nil, 原因`：工具层的失败要能变成模型读得到的文字，抛出去连整轮
-- 对话一起没，而模型连"我调的那个工具炸了"都看不到。
local function ask(id, method, params)
  local module = client()
  if not module then
    return nil, "没有 mcp.client：先 require \"mcp.client\" 或 state.publish(\"mcp.client\", …)"
  end
  local called, result, err = pcall(module.request, { id = id, method = method, params = params })
  if not called then return nil, tostring(result) end
  if result == nil then return nil, tostring(err or "没有返回") end
  return result
end

local function clean(text)
  return (text:gsub("[^%w_%-]", "_"))
end

-- 截断会把两个长名字压成同一个，所以尾巴挂原名的摘要而不是随机数：同一份
-- `tools/list` 重放两次必须得到同一批名字，否则上一轮注册的工具再也调不到。
local function digest(text)
  local hash = 2166136261
  for index = 1, #text do
    hash = ((hash ~ text:byte(index)) * 16777619) & 0xFFFFFFFF
  end
  return ("%08x"):format(hash)
end

local function exposed_name(id, tool)
  local base = PREFIX .. clean(id) .. "__" .. clean(tool)
  if #base <= MAX_NAME then return base end
  local tail = "_" .. digest(base)
  return base:sub(1, MAX_NAME - #tail) .. tail
end

-- 每个服务器一张"工具表里的名字 → 服务端自己的名字"对照，`tools` 每次重列时
-- 整张换掉：同名但换了实现的服务器不该继续命中上一轮的映射。
local alias = {}

local function schema_of(tool)
  local schema = tool.inputSchema
  if type(schema) ~= "table" or next(schema) == nil then
    return { type = "object", properties = {} }
  end
  return schema
end

-- 收下一整页。坏记录跳过而不是整台作废：一条畸形条目不该让其余工具都调不到。
local function absorb(id, result, map, taken, out)
  for _, tool in ipairs(type(result.tools) == "table" and result.tools or {}) do
    local raw = type(tool) == "table" and tool.name
    -- 同一个名字列两遍（游标回环）时只认第一遍：第二遍换个后缀注入，等于给模型
    -- 一个行为相同、名字不同的影子工具。
    if type(raw) == "string" and raw ~= "" and not map.originals[raw] then
      local base, name, serial = exposed_name(id, raw), exposed_name(id, raw), 1
      while taken[name] do
        serial = serial + 1
        local suffix = "_" .. serial
        name = base:sub(1, MAX_NAME - #suffix) .. suffix
      end
      taken[name] = true
      map[name] = raw
      map.originals[raw] = true
      out[#out + 1] = {
        name = name,
        description = type(tool.description) == "string" and tool.description or "",
        schema = schema_of(tool),
      }
    end
  end
end

--- 一台服务器现在有哪些工具。失败返回 `nil, 原因`。
function M.tools(id)
  if type(id) ~= "string" or id == "" then
    error(("mcp.tools: 服务器 id 必须是非空字符串，收到 %s"):format(type(id)), 2)
  end

  local map, taken, out = { originals = {} }, {}, {}
  local cursor, seen, pages = nil, {}, 0
  while pages < MAX_PAGES do
    -- 在发请求之前查重：服务器把同一个游标再给一遍时，再要一次只会把同一批工具
    -- 当新工具注入第二份。
    if cursor ~= nil then
      if seen[cursor] then break end
      seen[cursor] = true
    end
    pages = pages + 1
    local result, err = ask(id, "tools/list", cursor and { cursor = cursor } or {})
    if not result then
      -- 第一页失败说明整台不可用；翻到一半失败时不能拿空表盖掉已经拿到的。
      if pages == 1 then return nil, ("mcp.tools(%s): %s"):format(id, err) end
      break
    end

    absorb(id, result, map, taken, out)
    cursor = result.nextCursor
    if type(cursor) ~= "string" or cursor == "" then break end
  end

  alias[id] = map
  return out
end

-- 工具表里的名字和服务端自己的名字都认。映射还没建立（没调过 `tools`）时按前缀
-- 拆一次，省得模型在"忘了先列一遍"的时候拿到一句看不懂的 unknown tool。
local function original(id, name)
  local map = alias[id]
  if map then
    if map[name] then return map[name] end
    if map.originals[name] then return name end
  end
  local prefix = PREFIX .. clean(id) .. "__"
  if name:sub(1, #prefix) == prefix then return name:sub(#prefix + 1) end
  return name
end

local function encode(value)
  local ok, text = pcall(host.json_encode, value)
  if ok and type(text) == "string" then return text end
  return "（structuredContent 无法编码）"
end

-- 一条文本消息只能装正文，所以图片/音频在这里退化成一句说明：`{text, ok}` 里
-- 没有放图的位置，装作没收到比说出来更糟。
local function render(result)
  if type(result) ~= "table" then return tostring(result) end
  local parts = result.content
  if type(parts) ~= "table" then
    if type(parts) == "string" then return parts end
    if result.structuredContent ~= nil then return encode(result.structuredContent) end
    return "（无内容）"
  end

  local texts = {}
  for _, part in ipairs(parts) do
    local kind = type(part) == "table" and part.type or nil
    local inner = type(part) == "table" and part.resource or nil
    if type(part) == "string" then
      texts[#texts + 1] = part
    elseif kind == "text" and type(part.text) == "string" then
      texts[#texts + 1] = part.text
    elseif type(inner) == "table" and type(inner.text) == "string" then
      texts[#texts + 1] = inner.text
    elseif kind ~= nil then
      texts[#texts + 1] = ("[%s 内容未展示]"):format(kind)
    end
  end
  if #texts == 0 then return "（无内容）" end
  return table.concat(texts, "\n")
end

--- 调一台服务器上的一个工具。永远返回 `{text, ok}`，从不抛出。
function M.call(id, name, args)
  if type(id) ~= "string" or id == "" then
    return { text = ("mcp.call: 服务器 id 必须是非空字符串，收到 %s"):format(type(id)), ok = false }
  end
  if type(name) ~= "string" or name == "" then
    return { text = ("mcp.call: 工具名必须是非空字符串，收到 %s"):format(type(name)), ok = false }
  end
  if args ~= nil and type(args) ~= "table" then
    return { text = ("mcp.call: %s 的参数必须是对象，收到 %s"):format(name, type(args)), ok = false }
  end

  local result, err = ask(id, "tools/call", { name = original(id, name), arguments = args or {} })
  if not result then
    return { text = ("调用 %s 的 %s 失败：%s"):format(id, name, err), ok = false }
  end
  return { text = render(result), ok = result.isError ~= true }
end

return M
