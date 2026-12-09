-- 工具表：模型能调用的全部工具，以及它们在请求体里的样子。
--
-- # 为什么同名注册默认报错
--
-- 静默覆盖是插件系统里最贵的失败：一个包悄悄换掉 read 的路径检查，事后没有
-- 任何痕迹能说明"这个工具什么时候不是内核的了"。所以覆盖必须由注册方自己
-- 说出来（`override = true`），并且把被换掉的所有者带回去，让装载器能记下来。
--
-- # 为什么 handler 的崩溃变成 ok=false 而不是往外抛
--
-- 工具跑在对话循环里，一次崩溃要变成一条模型能读到的 tool_result 才对得上
-- "模型发起了调用"这个事实；抛出到循环外，整轮对话连同前面已经花掉的 token
-- 一起没了，而模型连"我调的那个工具炸了"都看不到。

local M = {}

local tools = {}

local EMPTY_SCHEMA = { type = "object", properties = {} }

-- 名字要被模型原样写进 JSON 再被各端点解析，所以先在这里挡住空名字、空格和
-- 超过 64 字符的名字：这些错误在请求那一端只会变成一句看不懂的 400。
local function check_name(name)
  if type(name) ~= "string" or name == "" then
    error(("tools.register: 工具名必须是非空字符串，收到 %s"):format(type(name)), 3)
  end
  if not name:match("^[%w_-]+$") or #name > 64 then
    error(("tools.register: %q 不能当工具名（只允许字母、数字、_ 和 -，最长 64）"):format(name), 3)
  end
end

local function deep(value)
  if type(value) ~= "table" then
    return value
  end
  local out = {}
  for key, item in pairs(value) do
    out[key] = deep(item)
  end
  return out
end

-- 深拷贝，不是直接存引用：注册之后调用方再改自己那张 schema 表，不该悄悄改掉
-- 下一步请求里给模型看的工具定义。
local function schema_of(def)
  local schema = def.schema or def.parameters
  if schema == nil then
    return deep(EMPTY_SCHEMA)
  end
  if type(schema) ~= "table" then
    error(("tools.register: %s 的 schema 必须是表，收到 %s"):format(def.name, type(schema)), 4)
  end
  if next(schema) == nil then
    return deep(EMPTY_SCHEMA)
  end
  -- 只写 properties 更常见（`{ path = {type="string"} }`），补上外层的纯抄写。
  if schema.type == nil and schema.properties == nil and schema["$ref"] == nil then
    return { type = "object", properties = deep(schema) }
  end
  return deep(schema)
end

--- 注册一个工具。成功返回 `true`；替换了已有工具时第二个返回值是被换掉的那条记录。
function M.register(def)
  if type(def) ~= "table" then
    error(("tools.register: 定义必须是表，收到 %s"):format(type(def)), 2)
  end
  check_name(def.name)

  if type(def.handler) ~= "function" then
    error(("tools.register: %s 缺 handler（必须是函数，收到 %s）")
      :format(def.name, type(def.handler)), 2)
  end
  if def.description ~= nil and type(def.description) ~= "string" then
    error(("tools.register: %s 的 description 必须是字符串"):format(def.name), 2)
  end

  local owner = def.owner or "kernel"
  local stack = tools[def.name]
  local existing = stack and stack[#stack] or nil
  if existing and not def.override then
    error(("tools.register: 工具名 %q 已经被 %q 注册，%q 想再用它；确实要替换就写 override = true")
      :format(def.name, existing.owner, owner), 2)
  end

  -- 同名注册进同一个栈，栈顶生效：被覆盖的那一份**不丢**，覆盖方撤掉时它自己
  -- 回来。以前这里是整只替换 —— 于是 `unregister` 无从实现，而"热换包"和
  -- "dispatch 拦一下再放行"要的都是同一件事：把上面那一层拿走，下面还在。
  stack = stack or {}
  tools[def.name] = stack
  stack[#stack + 1] = {
    name = def.name,
    description = def.description or "",
    schema = schema_of(def),
    handler = def.handler,
    owner = owner,
    strict = def.strict == true or nil,
  }

  if existing then
    return true, {
      name = def.name,
      previous_owner = existing.owner,
      new_owner = owner,
      depth = #stack,
    }
  end
  return true
end

-- 当前生效的那一条。栈空的名字当成没有：注册过再被撤掉，模型不该还看见它。
local function top(name)
  local stack = tools[name]
  if not stack then
    return nil
  end
  return stack[#stack]
end

--- 摘掉某个 owner 注册的全部工具，被它覆盖的那一份自动回到栈顶。
---
--- 返回摘掉了几条。owner 是"谁注册的"（内核是 `kernel`，包用 `mcp:<id>` /
--- `plugin:<id>`），所以卸载一个包只要给它自己的 owner，不会碰到别人的工具。
function M.unregister(owner)
  if type(owner) ~= "string" or owner == "" then
    error(("tools.unregister: owner 必须是非空字符串，收到 %s"):format(type(owner)), 2)
  end
  local removed = 0
  for name, stack in pairs(tools) do
    local kept = {}
    for _, item in ipairs(stack) do
      if item.owner == owner then
        removed = removed + 1
      else
        kept[#kept + 1] = item
      end
    end
    if #kept == 0 then
      tools[name] = nil
    else
      tools[name] = kept
    end
  end
  return removed
end

--- 清空整张表，返回清掉了几条。
---
--- 每个回合开头都要从"只有内核工具"开始：`cli.main` 的工具表是按需重建的，
--- 而注册表是模块级状态、活着整个进程。没有这个函数，同一进程里第二次建表
--- 就会撞上"工具名已经被注册"——`--serve` 的第二条消息就是这么死的。
function M.reset()
  local cleared = 0
  for name, stack in pairs(tools) do
    cleared = cleared + #stack
    tools[name] = nil
  end
  return cleared
end

--- 某个工具现在由谁提供。给日志和"这个工具是谁的"这类问题用。
function M.owner_of(name)
  local def = top(name)
  return def and def.owner or nil
end

-- 把 handler 的返回值收成契约里的那三个字段：字符串当正文，表按字段读，nil 加
-- 第二个返回值当失败——工具自己报错时最自然的写法就是 `return nil, "为什么"`。
local function shape(value, err, name)
  if value == nil then
    local reason = err ~= nil and tostring(err) or "没有返回任何内容"
    return { text = ("工具 %s 失败：%s"):format(name, reason), images = {}, ok = false }
  end
  if type(value) == "string" then
    return { text = value, images = {}, ok = true }
  end
  if type(value) ~= "table" then
    return {
      text = ("工具 %s 返回了 %s，只能是字符串或 {text, images, ok}"):format(name, type(value)),
      images = {},
      ok = false,
    }
  end
  local text = value.text
  if text == nil then
    text = ""
  elseif type(text) ~= "string" then
    text = tostring(text)
  end
  local images = {}
  if type(value.images) == "table" then
    for index, image in ipairs(value.images) do
      images[index] = image
    end
  end
  return { text = text, images = images, ok = value.ok ~= false }
end

--- 调一个工具。永远返回 `{text, images, ok}`，从不抛出。
function M.call(name, args, ctx)
  local def = top(name)
  if not def then
    return {
      text = ("没有名为 %q 的工具。已注册：%s")
        :format(tostring(name), table.concat(M.names(), ", ")),
      images = {},
      ok = false,
    }
  end
  if args ~= nil and type(args) ~= "table" then
    return {
      text = ("工具 %s 的参数必须是对象，收到 %s"):format(name, type(args)),
      images = {},
      ok = false,
    }
  end

  -- 包可以拦在任何工具前面：`dispatch` 上有一条 `tool.<名字>` 就走它，没有就走
  -- 注册表里的实现。这是"包能覆盖内核"这句话在工具这一层的落点 —— 也是唯一
  -- 能表达"看一眼再放行"的地方（`override = true` 只能整只换掉，放不了行）。
  local dispatch = package.loaded["dispatch"]
  if type(dispatch) == "table"
    and type(dispatch.has) == "function" and dispatch.has("tool." .. name)
    and type(dispatch.call) == "function" then
    local ran, value, err = pcall(dispatch.call, "tool." .. name,
      { name = name, args = args or {}, ctx = ctx })
    if not ran then
      return { text = ("工具 %s 的拦截链抛错：%s"):format(name, tostring(value)),
        images = {}, ok = false }
    end
    return shape(value, err, name)
  end

  local called, value, err = pcall(def.handler, args or {}, ctx)
  if not called then
    return { text = ("工具 %s 抛错：%s"):format(name, tostring(value)), images = {}, ok = false }
  end
  return shape(value, err, name)
end

--- 所有工具名，排过序：结果会进日志和请求体，pairs 的顺序不该让两次一样的行为
--- 看起来不一样。
function M.names()
  local list = {}
  for name, stack in pairs(tools) do
    -- 栈空了等于没注册：`unregister` 之后模型不该还看见这个名字。
    if #stack > 0 then
      list[#list + 1] = name
    end
  end
  table.sort(list)
  return list
end

--- 请求体里的 `tools` 数组。
function M.schemas()
  local out = {}
  for index, name in ipairs(M.names()) do
    local def = top(name)
    out[index] = {
      type = "function",
      ["function"] = {
        name = def.name,
        -- 空描述不如不写：有的端点会把它当成一句空话显示给模型。
        description = def.description ~= "" and def.description or nil,
        -- 副本：调用方拿到的是"这一刻的定义"，不是注册表的把手。
        parameters = deep(def.schema),
        strict = def.strict,
      },
    }
  end
  return out
end

return M
