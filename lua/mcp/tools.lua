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
--
-- `map.schemas`（服务端原名 → inputSchema）是给报错文案用的：参数被服务器判成
-- invalid params 时，模型要知道那个字段叫什么、是不是必填，光有一句
-- "invalid params" 它只能把同一份参数再发一遍。
local alias = {}

local function schema_hint(id, name)
  local map = alias[id]
  local raw = map and map.schemas and map.schemas[name]
  if type(raw) ~= "table" then return "" end
  local required = type(raw.required) == "table" and table.concat(raw.required, ", ") or ""
  local fields = {}
  if type(raw.properties) == "table" then
    for key in pairs(raw.properties) do fields[#fields + 1] = key end
    table.sort(fields)
  end
  if #fields == 0 and required == "" then return "" end
  return ("（%s 的参数：%s%s）"):format(name,
    #fields > 0 and table.concat(fields, ", ") or "（无声明字段）",
    required ~= "" and ("；必填：" .. required) or "")
end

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
      local schema = schema_of(tool)
      map.schemas[raw] = schema
      out[#out + 1] = {
        name = name,
        description = type(tool.description) == "string" and tool.description or "",
        schema = schema,
      }
    end
  end
end

--- 一台服务器现在有哪些工具。失败返回 `nil, 原因`。
---
--- 第三种返回是一张 `notes`（也挂在 `out.notes` 上）：翻页没走完的时候它一定非
--- 空，因为那时候"列出来的工具是**不全的**"这件事必须被说出来。
---
--- 三种翻页异常以前全是**静默**的：
---   * 服务器把同一个 nextCursor 又给一遍（回环）→ 停下，但既不报错也不提示，调用
---     方以为这就是全部工具
---   * 游标永远走不完 → MAX_PAGES=20 用完就退，也是静默的，模型少了几十个工具而
---     没人知道
---   * 翻到第 7 页时那一条请求超时 → 前 6 页留下、第 7 页的错直接被丢掉，用户看到
---     一张看起来正常的短清单
--- 静默截断在"装了包但模型看不到工具"这类账上是最贵的一种：模型不会说"我少了个
--- 工具"，它只会绕开这个能力。所以这三种都出一条 warn（host.log 打到 stderr，模型
--- 和用户都看得见）并留在 notes 里。
function M.tools(id)
  if type(id) ~= "string" or id == "" then
    error(("mcp.tools: 服务器 id 必须是非空字符串，收到 %s"):format(type(id)), 2)
  end

  local map, taken, out = { originals = {}, schemas = {} }, {}, {}
  local notes = {}
  local function note(text)
    notes[#notes + 1] = text
    -- 走 host.log（= stderr，见 host/lua.rs），和 loader/pack 的告警同一个出口；
    -- 没有这个宿主函数就退回 stderr 直写，不因为"想留句话"炸掉一次列工具。
    if type(host.log) == "function" then
      pcall(host.log, { level = "warn", text = text })
    else
      io.stderr:write(text .. "\n")
    end
  end

  local cursor, seen, pages = nil, {}, 0
  -- `pending` 的意思是"这个 while 是被页数上限撞停的"（服务器还在给新游标）。每一次
  -- 主动 break 都要把它关掉 —— 否则环回 / 中途失败也会再挨一条 MAX_PAGES 的告警，
  -- 真正的死因反倒被一条不成立的指控遮住。
  local pending = false
  while pages < MAX_PAGES do
    -- 在发请求之前查重：服务器把同一个游标再给一遍时，再要一次只会把同一批工具
    -- 当新工具注入第二份。
    if cursor ~= nil then
      if seen[cursor] then
        note(("mcp.tools(%s): 服务器把 nextCursor %q 又给了一遍（第 %d 页回到老游标），"
          .. "到此为止，已收下 %d 个工具；它说还有更多，但照它的游标永远走不完"):format(
          id, cursor, pages + 1, #out))
        pending = false
        break
      end
      seen[cursor] = true
    end
    pages = pages + 1
    local result, err = ask(id, "tools/list", cursor and { cursor = cursor } or {})
    if not result then
      -- 第一页失败说明整台不可用；翻到一半失败时不能拿空表盖掉已经拿到的。
      if pages == 1 then return nil, ("mcp.tools(%s): %s"):format(id, err) end
      note(("mcp.tools(%s): 翻到第 %d 页时失败：%s；前面 %d 个工具留着用，第 %d 页以后的"
        .. "没有收（这张清单不全）"):format(id, pages, tostring(err), #out, pages))
      pending = false
      break
    end

    absorb(id, result, map, taken, out)
    cursor = result.nextCursor
    if type(cursor) ~= "string" or cursor == "" then
      pending = false
      break
    end
    pending = true
  end

  if pending then
    note(("mcp.tools(%s): %d 页（MAX_PAGES）翻完了服务器还在给新的 nextCursor，"
      .. "只收下前 %d 个工具（这张清单不全）"):format(id, MAX_PAGES, #out))
  end

  alias[id] = map
  out.notes = notes
  return out, nil, notes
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

-- MCP 的 content 是**一串块**，模型能读的不只有 text：
--   text            → 正文
--   image           → host 的图片通道（`{url = "data:...;base64,..."}`，和 read_image 同一个形状）
--   resource.text   → 正文（内嵌的文本资源）
--   resource.blob   → 是图片就进图片通道，否则留一句说明
--   resource_link   → 名字 + uri（模型据此决定要不要再读一次）
--   audio / 其它     → 一句说明（`{text, ok}` 里没有放音频的位置，装作没收到比如实说更糟）
--
-- 以前这里一律只拼字符串，图片被写成 `[image 内容未展示]` —— 用户看得见截图、
-- 模型看不见，而"调用浏览器工具拿张图"正是 chrome-devtools 最常见的用法。
-- 图片通道是现成的：`tools.registry.shape` 本来就收 `{text, images, ok}`，
-- `read_image` 用的就是它（见 lua/tools/image.lua）。

-- 只有这两家 MIME 能进图片通道：llm/wire.lua 的 image_part 对其它 mime 会直接丢掉，
-- 与其静默丢掉不如在正文里说清楚"这里有一张音频/别的文件"。
local function data_url(mime, b64)
  if type(mime) ~= "string" or mime == "" then return nil end
  if type(b64) ~= "string" or b64 == "" then return nil end
  return ("data:%s;base64,%s"):format(mime, (b64:gsub("%s", "")))
end

local function picture(mime, b64)
  if type(mime) ~= "string" or mime:sub(1, 6) ~= "image/" then return nil end
  return data_url(mime, b64)
end

local function render(result)
  local images = {}
  local function add_image(url)
    images[#images + 1] = { url = url }
  end

  if type(result) ~= "table" then return tostring(result), images end
  local parts = result.content
  if type(parts) ~= "table" then
    -- content 不是数组：老实现把 content 直接给字符串。structuredContent 是
    -- 结构化结果（没 content 时的正路），有就编码成 JSON 让模型读得到。
    if type(parts) == "string" then return parts, images end
    if result.structuredContent ~= nil then return encode(result.structuredContent), images end
    return "（无内容）", images
  end

  local texts = {}
  for _, part in ipairs(parts) do
    local kind = type(part) == "table" and part.type or nil
    local inner = type(part) == "table" and part.resource or nil
    if type(part) == "string" then
      texts[#texts + 1] = part
    elseif kind == "text" and type(part.text) == "string" then
      texts[#texts + 1] = part.text
    elseif kind == "image" then
      local url = picture(part.mimeType, part.data)
      if url then
        add_image(url)
        texts[#texts + 1] = ("[图片 %s，随这次结果附在对话里，你可以直接看]"):format(
          tostring(part.mimeType))
      else
        texts[#texts + 1] = ("[图片内容拿不到：mimeType=%s，data=%s]"):format(
          tostring(part.mimeType), type(part.data) == "string" and (#part.data .. " 字节") or "缺失")
      end
    elseif type(inner) == "table" and type(inner.text) == "string" then
      -- 内嵌的文本资源：正文就是它的可读部分。
      texts[#texts + 1] = inner.text
    elseif type(inner) == "table" and type(inner.blob) == "string" then
      -- blob 是 base64 的二进制资源：图片进图片通道，其它的留一句说明。
      local uri = inner.uri or ""
      local url = picture(inner.mimeType, inner.blob)
      if url then
        add_image(url)
        texts[#texts + 1] = ("[资源图片 %s（%s），随这次结果附在对话里]"):format(uri, tostring(inner.mimeType))
      else
        texts[#texts + 1] = ("[二进制资源 %s（%s，%d 字符 base64）没有展开]"):format(
          uri, tostring(inner.mimeType), #inner.blob)
      end
    elseif kind == "resource_link" then
      -- 链接：名字和 uri 是模型唯一能用上的两个字段，以前只写了 `[resource_link 内容未展示]`。
      local uri = type(part.uri) == "string" and part.uri or ""
      local name = type(part.name) == "string" and part.name or ""
      texts[#texts + 1] = ("[资源引用：%s%s]"):format(
        name ~= "" and name or "(无名)", uri ~= "" and (" → " .. uri) or "")
    elseif kind ~= nil then
      texts[#texts + 1] = ("[%s 内容未展示]"):format(kind)
    end
  end
  -- structuredContent 和 content 同时给时都要：有的服务器把摘要放 content、明细放
  -- structuredContent，只取一边就是丢。
  if result.structuredContent ~= nil then
    texts[#texts + 1] = encode(result.structuredContent)
  end
  if #texts == 0 then return "（无内容）", images end
  return table.concat(texts, "\n"), images
end

--- 调一台服务器上的一个工具。永远返回 `{text, images, ok}`，从不抛出。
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
    -- 失败的分两种，模型看到的第一句就该指出是哪一种：
    --   * 参数不对（-32602 / invalid params）→ 说清要改哪个字段，附上该工具的 schema 要点
    --   * 其它 → 原样带回去（里面已经有"慢"还是"退出了"的判词，见 client.receive）
    local bad_params = type(err) == "string"
      and (err:find("-32602", 1, true) or err:lower():find("invalid params", 1, true))
    local hint = ""
    if bad_params then
      hint = "；这是参数不合 schema，不要重试同一份参数，按工具说明改正后再调"
        .. schema_hint(id, original(id, name))
    end
    return {
      text = ("调用 %s 的 %s 失败：%s%s"):format(id, name, tostring(err), hint),
      ok = false,
    }
  end
  local text, images = render(result)
  if result.isError == true then
    -- isError=true 是工具自己报的错（比如 uid 过期、页面没打开），不是内核或传输挂了：
    -- 模型该据此改参数重试，而不是以为这台服务器死了。措辞要让它一眼分出这两件事。
    return {
      text = ("%s 报告失败（isError=true，工具自己返回的错误，说明它在跑）：\n%s"
        .. "\n——按上面的信息改法重试；同样的调用重试一次不会变好。"):format(name, text),
      images = images,
      ok = false,
    }
  end
  return { text = text, images = images, ok = true }
end

return M
