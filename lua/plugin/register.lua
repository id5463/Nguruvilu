-- 进程插件发来的 register / next 两帧，在内核这一侧的落脚点。
--
-- # 为什么需要这个文件
--
-- `dispatch` 是内核的路由链，可它只认 Lua 函数。进程插件在另一个进程里，握不
-- 到函数，只能发一帧 JSON。中间必须有人把"某个插件声称自己拥有某条路由"翻译成
-- 链上的一层，否则插件发 register 只会撞上"这条路由不存在"。这个文件就是那层
-- 翻译：插件注册的路由真的进链，插件要往下放行时真的能落到内核默认实现。
--
-- # 为什么续行要靠"预约"而不是自己再调一次 dispatch.call
--
-- `dispatch.call` 永远从链头开始。插件站在链头，它说"往下放行"时如果直接 call
-- 一次，第一个撞上的就是它自己，转不出来。所以 next 先在链上预约一跳（谁的、
-- 跳几层），再从链头进；轮到被预约的那一层时它自己让开，往下交。
--
-- # 为什么同一插件重复 register 不报错
--
-- 插件重载会把它那一份路由再发一遍。第二次照样返回 true 但不往链上再插一层，
-- 否则每重载一次链就长一截，最后同一段代码被执行 N 遍。

local M = {}

-- 路由名 → 插件 id → 那条记录。链的排序归 `dispatch` 管，这里只记"谁注册过"。
local routes = {}

-- 路由名 → 预约栈。用栈而不是一格：插件放行到内核、内核又调回同一插件的路由时，
-- 两层预约得同时存在，一格会被后一次盖掉。
local waiting = {}

-- 兄弟模块从装配结果里取，不 require：require 会把本文件绑死在装配那一刻的那份
-- dispatch 上，包把 dispatch 换掉之后这里就还在往旧表里注册。
local function dispatch_of(spec)
  if type(spec.dispatch) == "table" then
    return spec.dispatch
  end
  return package.loaded["dispatch"]
end

local function top_of(name)
  local stack = waiting[name]
  return stack and stack[#stack] or nil
end

-- 只有栈顶还是自己那一跳时才能弹：被预约的那一层已经弹过，这里不该再弹第二次。
local function release(name, item)
  local stack = waiting[name]
  if stack and stack[#stack] == item then
    stack[#stack] = nil
  end
end

--- 插件在链上占的那一层：有人预约了就化身成"让开"的跳板，没人预约就真去执行。
---
--- 为什么撞见别人的预约要让开：预约总是从链头往下走的，能先撞上说明自己在被预约
--- 的那层上面，而 next 说的是"从我的位置往下"，站在上面的本不在这一段路上。
local function trampoline(entry)
  return function(args, next_layer)
    -- 撤销之后链上可能还留着这一层（`dispatch` 没有"摘一层"这个动作，见
    -- `M.unregister`）：`entry.gone` 一立起来，这一层就是透明跳板 —— 直接放行，
    -- 不让已经停掉的插件继续被调到。留着空档而不摘层，是因为链的层号是相对
    -- 位置算的，抽掉一层会让别人 `next(2)` 跳到另一处去。
    if entry.gone then
      return next_layer(1, args)
    end

    local claim = top_of(entry.name)
    if claim then
      if claim.plugin_id == entry.plugin_id then
        release(entry.name, claim)
        return next_layer(claim.layer, args)
      end
      return next_layer(1, args)
    end

    if entry.handler then
      -- handler 是别人的代码（包里的、进程插件桥接的）。它抛错不该把内核的路由链
      -- 连坐：`dispatch.call` 明确把错误往外抛，调用方会当成"内核坏了"。这里
      -- 收成 `nil, 原因`，因为契约里 handler 的两个返回值就是这个形状，调用方
      -- 已经会读第二个值。不是"不许抛错"的替代品 —— 是别让它变成整链的错。
      local ran, value, err = pcall(entry.handler, args, next_layer)
      if not ran then
        return nil, ("plugin.register: 插件 %q 的 %q 处理时出错：%s")
          :format(entry.plugin_id, entry.name, tostring(value))
      end
      return value, err
    end

    -- 进程插件的路由要靠协议层把参数送过去、把结果接回来；没接上就说清楚缺什么，
    -- 而不是让内核调用方收到一个像"路由没实现"的空结果。
    return nil, ("plugin.register: 插件 %q 注册的 %q 没有可执行的 handler"
      .. "（进程插件要把协议层的桥接函数作为 handler 传进来）")
      :format(entry.plugin_id, entry.name)
  end
end

-- 参数形状的检查。**返回** `nil, 原因` 而不是 error：同一个模块里 `register` 对
-- 坏参数抛错、缺 dispatch 却返回 false，"失败"有两种读法，调用方没法用一种写法接住。
-- 现在参数不对和进不了链都是 `false, 原因`（第三个值区分"是参数的问题"），
-- 调用方能统一写成 `if not ok then 报 why`。
local function check_id(spec, what)
  if type(spec.plugin_id) ~= "string" or spec.plugin_id == "" then
    return nil, ("%s: plugin_id 必须是非空字符串，收到 %s"):format(what, type(spec.plugin_id))
  end
  if type(spec.name) ~= "string" or spec.name == "" then
    return nil, ("%s: name 必须是非空字符串，收到 %s"):format(what, type(spec.name))
  end
  return true
end

--- 插件声称拥有某条路由。成功返回 `true`；进不了链返回 `false` 和原因。
function M.register(spec)
  if type(spec) ~= "table" then
    return false, ("plugin.register: 参数必须是表，收到 %s"):format(type(spec))
  end
  local ids_ok, ids_err = check_id(spec, "plugin.register")
  if not ids_ok then
    return false, ids_err
  end
  if spec.handler ~= nil and type(spec.handler) ~= "function" then
    return false, ("plugin.register: %q 的 handler 必须是函数，收到 %s")
      :format(spec.name, type(spec.handler))
  end

  local dispatch = dispatch_of(spec)
  if type(dispatch) ~= "table" or type(dispatch.register) ~= "function" then
    return false, ("plugin.register: 没有 dispatch 模块，%q 没法进链"):format(spec.name)
  end

  local owned = routes[spec.name]
  if not owned then
    owned = {}
    routes[spec.name] = owned
  end

  local entry = owned[spec.plugin_id]
  if entry then
    -- 重载只换实现，不换位置：链上的顺序是插件第一次注册时定下的。
    if spec.handler ~= nil then
      entry.handler = spec.handler
    end
    -- `gone` 必须清掉：撤掉一个包之后又重新装载它，插件会再发一遍 register。
    -- 留着 gone 的后果是那一条路由**永远**是透明跳板 —— 装回来了、进程在跑、
    -- 描述也对，但每一次调用都落到内核那层，看起来像插件拒绝了路由
    -- （`trampoline` 只在 gone 时才放行）。重注册就是"我要这条路由了"的意思。
    entry.gone = nil
    return true
  end

  entry = { plugin_id = spec.plugin_id, name = spec.name, handler = spec.handler }
  owned[spec.plugin_id] = entry

  dispatch.register(spec.name, trampoline(entry))
  return true
end

--- 撤销一个插件在某条路由上的注册（`loader.revoke` 停掉插件后走这里）。
---
--- # 为什么需要它
---
--- 停掉一个插件（`plugin.protocol.stop`）只杀进程，`dispatch` 的链上那一层还挂着。
--- 链上没有"摘掉一层"的动作（`dispatch` 只导出 register/call/names/has），摘一层会让
--- 层号对不上别人的 `next(2)`。所以撤销做的是把 `entry.gone` 立起来：那一层从此
--- 透明（见 `trampoline`），再调到它在路由开头就放行，不再碰死插件。
---
--- # 两种调用形状
---
--- `unregister { plugin_id = 谁, name = 哪条路由 }` —— 撤一条（注册的那一侧知道路由名）。
--- `unregister(plugin_id)` —— 把这个插件**所有**路由都撤掉，返回撤了几条。
---
--- 第二种是给 `loader.revoke` 用的：撤销手里只有账本/清单上的那一步 id（就是插件 id），
--- 没有路由名的任何线索 —— 路由名是插件自己在 describe / register 里说的，从没记进
--- 包清单。以前只收表，于是 revoke 那侧连一行都写不出来；而"要撤的人只有 id"是常态，
--- 所以形状就该在**本模块**补，别让调用方拿 `routes_of` 拼一圈再逐条撤（那多出一步
--- 遍历，还会在两条之间留下"撤了一半"的窗口）。
---
--- 幂等：没注册过、已经撤过都返回 `true`（按 id 撤则返回 0）—— 卸载路径会重复跑到这里。
function M.unregister(spec)
  if type(spec) == "string" or type(spec) == "number" then
    -- 按 id 来：这个插件注册过的每条路由都立起 gone。
    local id = tostring(spec)
    local cleared = 0
    -- `routes` 的键顺序不保证，但这里只计数、不看顺序；每条都是独立的两行赋值。
    for _, entry in pairs(routes) do
      local one = entry[id]
      if one and not one.gone then
        one.gone = true
        one.handler = nil
        cleared = cleared + 1
      end
    end
    return cleared
  end
  if type(spec) ~= "table" then
    return false, ("plugin.unregister: 参数必须是表或插件 id 字符串，收到 %s")
      :format(type(spec))
  end
  local ids_ok, ids_err = check_id(spec, "plugin.unregister")
  if not ids_ok then
    return false, ids_err
  end
  local owned = routes[spec.name]
  local entry = owned and owned[spec.plugin_id]
  if not entry then
    return true
  end
  entry.gone = true
  entry.handler = nil
  -- 记录还留着：`next` 要能分辨"这个插件从来没注册过"和"刚被撤掉"，
  -- 而且重注册要走回 `register` 的"换实现不换位置"那条路。
  return true
end

--- 一个插件现在在哪些路由上注册过（撤销后再注册、卸载时按它逐个撤）。
---
--- 排序：结果会进日志和断言，pairs 的顺序不保证。
function M.routes_of(plugin_id)
  local out = {}
  for name, owned in pairs(routes) do
    local entry = owned[plugin_id]
    if entry and not entry.gone then out[#out + 1] = name end
  end
  table.sort(out)
  return out
end

--- 插件说"这一跳我不接，从我这层往下数第 layer 层继续"。返回那一层的结果。
function M.next(spec)
  if type(spec) ~= "table" then
    error(("plugin.next: 参数必须是表，收到 %s"):format(type(spec)), 2)
  end
  local ids_ok, ids_err = check_id(spec, "plugin.next")
  if not ids_ok then
    return nil, ids_err
  end

  local layer = spec.layer == nil and 1 or spec.layer
  if type(layer) ~= "number" or layer ~= math.floor(layer) or layer < 1 then
    -- 0 和负数会回到自己或更上面，那是死循环不是放行。
    return nil, ("plugin.next: layer 必须是不小于 1 的整数，收到 %s")
      :format(tostring(spec.layer))
  end
  if spec.args ~= nil and type(spec.args) ~= "table" then
    return nil, ("plugin.next: args 必须是表，收到 %s"):format(type(spec.args))
  end

  local owned = routes[spec.name]
  local entry = owned and owned[spec.plugin_id]
  if not entry or entry.gone then
    return nil, ("plugin.next: 插件 %q 没有注册过路由 %q（或已被撤销）")
      :format(spec.plugin_id, spec.name)
  end

  local dispatch = dispatch_of(spec)
  if type(dispatch) ~= "table" or type(dispatch.call) ~= "function" then
    return nil, ("plugin.next: 没有 dispatch 模块，%q 放行不了"):format(spec.name)
  end

  local claim = { plugin_id = spec.plugin_id, layer = layer }
  local stack = waiting[spec.name]
  if not stack then
    stack = {}
    waiting[spec.name] = stack
  end
  stack[#stack + 1] = claim

  -- pcall 只为把预约撤掉：真出错时那一跳还留在栈上，下一次放行会跳到别人身上去。
  local called, result, err = pcall(dispatch.call, spec.name, spec.args)
  release(spec.name, claim)
  if not called then
    error(result, 0)
  end

  return result, err
end

return M
