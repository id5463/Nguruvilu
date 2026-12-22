-- `ngu config` —— 读、写、看设置。
--
-- # 为什么要有这条命令
--
-- 设置文件一直是能读能写的（`settings.write` 支持点号路径、原子写、写前校验），
-- 但没有任何入口调它。结果是所有值都停在默认值上，用户改不了模型也换不了 API。
-- 这个文件就是那个缺掉的入口：它不做判断，只把 argv 翻译成一次 read 或 write。
--
-- # 值怎么变成类型
--
-- 命令行只有字符串。"50" 该是数字还是字符串、"true" 该是布尔还是文本，靠猜是
-- 猜不准的：模型名本来就可能叫 "1234"。所以规则只有一条 —— 只转纯数字和
-- true/false，其余原样当字符串，并且 `set` 完把写进去的值和它的类型都打出来，
-- 让用户看得见刚才到底写了什么。

local M = {}

--- 打印一个值。密码类的打码，表压成一行 JSON。
local function show(value, mask)
  if value == nil then
    return "(没有)"
  end
  if type(value) == "string" then
    -- 打码按**字符**切，不按字节：key 里可以有中文，`sub(1, 4)` 会把一个字劈成两半
    -- → 终端上一段乱码（往 JSON 里写就是非法 UTF-8，host.json_encode 直接抛）。
    if mask and #value > 4 then
      local chars = utf8.len(value)
      local head = chars and value:sub(1, utf8.offset(value, math.min(3, chars + 1)) - 1)
        or value:sub(1, 4)
      return head .. "..." .. ("(%d 位)"):format(#value)
    end
    return value
  end
  if type(value) == "table" then
    -- pcall：打印的值来自用户/包的 settings.json，里面可以是非法 UTF-8 或函数；
    -- 裸调 `host.json_encode` 遇到那种值是**抛错**，`ngu config list` 会崩在
    -- 半路（前面几行已经打出去了）。编不出来就说"(表)"。
    if type(host) == "table" and type(host.json_encode) == "function" then
      local ok, encoded = pcall(host.json_encode, value)
      if ok and type(encoded) == "string" then return encoded end
    end
    return "(表)"
  end
  return tostring(value)
end

--- 键名里带这些的，打印时打码。
local function is_secret(key)
  return key:find("key", 1, true) ~= nil
    or key:find("token", 1, true) ~= nil
    or key:find("secret", 1, true) ~= nil
end

--- 命令行字符串 → 写进设置的值。
---
--- 只认两种：整串是数字、整串是 true/false。别的原样留着 —— "0.5" 是数字，
--- "1e3" 也当数字，但 "deepseek-v4.1-flash" 里有点有横线，一动就毁了。
local function coerce(raw)
  if raw == "true" then return true end
  if raw == "false" then return false end
  if raw:match("^%-?%d+$") then
    return math.tointeger(tonumber(raw)) or tonumber(raw)
  end
  if raw:match("^%-?%d+%.%d+$") then
    return tonumber(raw)
  end
  return raw
end

--- 列出所有设置。读的是合并后的值，也就是"现在到底用哪个"。
local function list(settings)
  local all = settings.effective()
  local keys, values = {}, {}
  local function walk(node, prefix)
    for key, value in pairs(node) do
      -- 数组整体当一个值印：`a.1`、`a.2` 这种不是可以 set 回去的键，
      -- 印出来只会让人以为它们能单独改。
      local path = prefix == "" and tostring(key) or (prefix .. "." .. tostring(key))
      if type(value) == "table" and #value > 0 then
        keys[#keys + 1] = path
        values[path] = value
      elseif type(value) == "table" then
        walk(value, path)
      else
        keys[#keys + 1] = path
        values[path] = value
      end
    end
  end
  walk(all, "")
  table.sort(keys)

  for _, key in ipairs(keys) do
    print(("%-28s %s"):format(key, show(values[key], is_secret(key))))
  end
  return 0
end

--- 入口。`positionals` 是 `config` 之后那几段。
function M.run(positionals, flags)
  local settings = require("settings")
  -- 坏文件：`load` 抛出的已经是人话（settings.explain）。这里不吞掉 —— 这个命令
  -- 就是来读设置的，文件坏了必须照着报，而不是按默认值假装读到了。
  -- 退出码 1（不是 0）：`config list` 打出默认值看起来完全正常，CI/脚本会误判。
  local loaded, load_err = pcall(settings.load, host.home)
  if not loaded then
    io.stderr:write(tostring(load_err):gsub("^.-:%d+: ", ""), "\n")
    return 1
  end

  local action = positionals[1]

  if action == nil or action == "list" then
    return list(settings)
  end

  if action == "path" then
    print(settings.path())
    return 0
  end

  if action == "get" then
    local key = positionals[2]
    if key == nil then
      io.stderr:write("用法：ngu config get <键>\n")
      return 2
    end
    local value = settings.read(key)
    if value == nil then
      io.stderr:write(("没有这个键：%s\n"):format(key))
      return 1
    end
    print(show(value, is_secret(key)))
    return 0
  end

  if action == "set" then
    local key, raw = positionals[2], positionals[3]
    if key == nil or raw == nil then
      io.stderr:write("用法：ngu config set <键> <值>\n")
      return 2
    end
    local value = coerce(raw)
    local ok, err = settings.write(key, value)
    if not ok then
      io.stderr:write(tostring(err), "\n")
      return 1
    end
    -- 回显写进去的是什么类型：`set max_steps 50` 之后用户该能看出它变成了数字。
    print(("%s = %s  (%s)"):format(key, show(value, is_secret(key)), type(value)))
    return 0
  end

  io.stderr:write(("不认识的 config 子命令：%s\n"):format(tostring(action)))
  io.stderr:write("可用：list / get <键> / set <键> <值> / path\n")
  return 2
end

return M
