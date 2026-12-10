-- 读装配清单：一个包声明它加载什么、按什么顺序。
--
-- # 为什么自己解析，不引 YAML 库
--
-- 装配清单用的是 YAML 的一个很小的子集：`key: value`、缩进、列表 `- `、以及
-- 块标量（`description: |-` 后面一段文本）。一个完整的 YAML 解析器要带上锚点、
-- 多文档、标签、流式标量这些东西，而它们在这份文件里一个都不会出现。自己解析
-- 这一百多行，换来的是插件作者写错缩进时能得到"第几行哪个键"而不是一个库的
-- 通用报错。
--
-- # 不支持的写法要报错，不能猜
--
-- 遇到本解析器不认识的形状，必须指出行号并说不支持——静默跳过一行会让
-- 一个包看起来装上了却少一个条目，那种 bug 比解析失败难查得多。
--
-- # 三条"看起来奇怪但是标准 YAML"的规则（实测真实包全都在用）
--
-- 1. **列表可以和父键同缩进**：`stages:` 的下一行直接顶格写 `- name: ...`。
--    早期版本按"缩进必须更深"处理，于是把刚建出来的 `stages` 弹出栈，列表项
--    挂到了根上 —— `manifest.stages` 长度 0，17 个真实包里 15 个一步都装不上。
-- 2. **块标量**：`description: |-` 后面那段多行文本（里面还带 `- ` 开头的行）。
--    不认它就会把正文行当成"既不是 key: value 也不是 - item"而整份清单报错。
-- 3. **键名里可能有 `$`**：真实清单里 `$schema` 就是这么写的。

local M = {}

local function indent_of(line)
  local spaces = line:match("^( *)")
  return #spaces
end

local function trim(text)
  return (text:gsub("^%s+", ""):gsub("%s+$", ""))
end

--- 去掉行尾注释，但保留引号里的 `#`。
local function strip_comment(line)
  local in_quote = nil
  for index = 1, #line do
    local char = line:sub(index, index)
    if in_quote then
      if char == in_quote then
        in_quote = nil
      end
    elseif char == '"' or char == "'" then
      in_quote = char
    elseif char == "#" then
      return line:sub(1, index - 1)
    end
  end
  return line
end

local function scalar(text)
  local value = trim(text)
  if value == "" then
    return nil
  end
  if value == "{}" then
    return {}
  end
  if value == "[]" then
    return {}
  end
  if value == "true" then
    return true
  end
  if value == "false" then
    return false
  end
  local number = tonumber(value)
  if number then
    return number
  end
  local quoted = value:match('^"(.*)"$') or value:match("^'(.*)'$")
  if quoted then
    return quoted
  end
  -- 行内映射 `{ key: value }`：只在装配清单里用到，够窄。
  local inline = value:match("^{(.*)}$")
  if inline then
    local map = {}
    for key, item in inline:gmatch("([%w_%-%.%$]+)%s*:%s*([^,]+)") do
      map[trim(key)] = scalar(item)
    end
    return map
  end
  return value
end

--- 收一段块标量的正文：从 `from` 行开始，直到出现比它更浅的非空行为止。
---
--- 正文的缩进由**第一行非空的行**决定，不靠父键缩进猜。YAML 就是这么定的，
--- 而且猜错代价很大：父键在列表项里时（`- description: |-`），按父缩进收会把
--- 后面缩进更深的兄弟键（`oneOf:`）一起吞进正文。
---
--- 返回正文和"下一行的下标"。末尾的空行不保留：块标量后面跟着的通常就是下一个键，
--- 把空行留下会让值多一个换行，而作者没法从清单上看出那一个换行是从哪来的。
local function block_body(lines, from, indent)
  local content = indent
  local probe = from
  while probe <= #lines do
    if trim(strip_comment(lines[probe])) ~= "" then
      content = indent_of(lines[probe])
      break
    end
    probe = probe + 1
  end

  local out = {}
  local index = from
  while index <= #lines do
    local raw = lines[index]
    local body = trim(strip_comment(raw))
    if body == "" then
      out[#out + 1] = ""
      index = index + 1
    elseif indent_of(raw) >= content then
      out[#out + 1] = raw:sub(content + 1)
      index = index + 1
    else
      break
    end
  end
  while #out > 0 and out[#out] == "" do
    table.remove(out)
  end
  return table.concat(out, "\n"), index
end

--- 解析一份装配清单。
function M.parse(text, origin)
  local lines = {}
  for raw in (text .. "\n"):gmatch("([^\n]*)\n") do
    lines[#lines + 1] = raw
  end

  local root = {}
  local stack = { { indent = -1, node = root } }
  local index = 1

  while index <= #lines do
    local raw = lines[index]
    local line = strip_comment(raw)
    local body = trim(line)
    local number = index
    index = index + 1

    if body ~= "" and body ~= "---" then
      local indent = indent_of(line)
      local list_item = body:match("^%-%s+(.*)$")

      -- 列表项允许和父键同缩进（`stages:` 下一行顶格 `- `），所以对列表项只在
      -- "比父层更浅"时收栈；键行仍然是 `<=`（同缩进的键是兄弟，必须收栈）。
      while #stack > 1 do
        local top = stack[#stack].indent
        if list_item ~= nil and indent < top then
          table.remove(stack)
        elseif list_item == nil and indent <= top then
          table.remove(stack)
        else
          break
        end
      end
      -- 同级列表项挂回**同一个列表**。
      --
      -- 走到这一行时，栈顶可能是一个**列表项**（缩进和当前相同）。以前直接拿栈顶
      -- 的 node 当父表，于是第二个 `- ` 被挂进了第一个条目里：`mcp:` 下写两台服务
      -- 器，解析出来只有一台（另一台藏在第一台的下标 1 里）。清单越像真实用法，
      -- 丢得越干净 —— 而"声明十步、实际装一步"是没人会去查的那种错。
      local frame = stack[#stack]
      local parent = (list_item ~= nil and frame.list ~= nil and indent == frame.indent)
        and frame.list or frame.node

      if list_item ~= nil then
        if type(parent) ~= "table" then
          error(("%s:%d：列表项出现在一个不是列表的位置"):format(origin, number), 0)
        end
        local item = {}
        parent[#parent + 1] = item
        local key, rest = list_item:match("^([%w_%-%.%$]+)%s*:%s*(.*)$")
        if key then
          local block = rest:match("^([|>]%-?)$")
          if block then
            local item_body, after = block_body(lines, index, indent)
            item[key] = block:sub(1, 1) == ">" and (item_body:gsub("%s*\n%s*", " ")) or item_body
            index = after
          else
            item[key] = scalar(rest)
          end
          stack[#stack + 1] = { indent = indent, node = item, list = parent }
        else
          local plain = scalar(list_item)
          if plain ~= nil then
            -- 这一条是标量（`- 名字`）。先占位的空条目就是它自己，直接覆盖那一格。
            parent[#parent] = plain
          end
          stack[#stack + 1] = { indent = indent, node = item, list = parent }
        end
      else
        local key, rest = body:match("^([%w_%-%.%$]+)%s*:%s*(.*)$")
        if not key then
          error(("%s:%d：这一行既不是 `key: value` 也不是 `- item`：%s")
            :format(origin, number, body), 0)
        end
        local block = rest:match("^([|>]%-?)$")
        if block then
          local text_body, after = block_body(lines, index, indent)
          local folded = block:sub(1, 1) == ">"
          parent[key] = folded and (text_body:gsub("%s*\n%s*", " ")) or text_body
          index = after
        else
          local value = scalar(rest)
          if value == nil then
            -- `key:` 后面什么都没有，是下一层的开始。它可能是映射也可能是列表，
            -- 而 YAML 靠下一行的形状决定——所以先建一张表，遇到列表项时它自然
            -- 变成数组（Lua 里数组就是表）。
            local child = {}
            parent[key] = child
            stack[#stack + 1] = { indent = indent, node = child }
          else
            parent[key] = value
          end
        end
      end
    end
  end

  return root
end

--- 从一个包目录读它的装配清单。没有这个文件时返回 `nil`，不是错误。
function M.read(dir)
  local path = dir .. "/assembly.yaml"
  if not host.fs.exists(path) then
    return nil
  end
  local text, err = host.fs.read(path)
  if not text then
    return nil, err
  end
  local ok, parsed = pcall(M.parse, text, path)
  if not ok then
    return nil, parsed
  end
  return parsed
end

return M
