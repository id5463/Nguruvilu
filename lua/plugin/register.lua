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
    local claim = top_of(entry.name)
    if claim then
      if claim.plugin_id == entry.plugin_id then
        release(entry.name, claim)
        return next_layer(claim.layer, args)
      end
      return next_layer(1, args)
    end

    if entry.handler then
      return entry.handler(args, next_layer)
    end

    -- 进程插件的路由要靠协议层把参数送过去、把结果接回来；没接上就说清楚缺什么，
    -- 而不是让内核调用方收到一个像"路由没实现"的空结果。
    return nil, ("plugin.register: 插件 %q 注册的 %q 没有可执行的 handler"
      .. "（进程插件要把协议层的桥接函数作为 handler 传进来）")
      :format(entry.plugin_id, entry.name)
  end
end

local function check_id(spec, what)
  if type(spec.plugin_id) ~= "string" or spec.plugin_id == "" then
    error(("%s: plugin_id 必须是非空字符串，收到 %s"):format(what, type(spec.plugin_id)), 3)
  end
  if type(spec.name) ~= "string" or spec.name == "" then
    error(("%s: name 必须是非空字符串，收到 %s"):format(what, type(spec.name)), 3)
  end
end

--- 插件声称拥有某条路由。成功返回 `true`；进不了链返回 `false` 和原因。
function M.register(spec)
  if type(spec) ~= "table" then
    error(("plugin.register: 参数必须是表，收到 %s"):format(type(spec)), 2)
  end
  check_id(spec, "plugin.register")
  if spec.handler ~= nil and type(spec.handler) ~= "function" then
    error(("plugin.register: %q 的 handler 必须是函数，收到 %s")
      :format(spec.name, type(spec.handler)), 2)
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
    return true
  end

  entry = { plugin_id = spec.plugin_id, name = spec.name, handler = spec.handler }
  owned[spec.plugin_id] = entry

  dispatch.register(spec.name, trampoline(entry))
  return true
end

--- 插件说"这一跳我不接，从我这层往下数第 layer 层继续"。返回那一层的结果。
function M.next(spec)
  if type(spec) ~= "table" then
    error(("plugin.next: 参数必须是表，收到 %s"):format(type(spec)), 2)
  end
  check_id(spec, "plugin.next")

  local layer = spec.layer == nil and 1 or spec.layer
  if type(layer) ~= "number" or layer ~= math.floor(layer) or layer < 1 then
    -- 0 和负数会回到自己或更上面，那是死循环不是放行。
    error(("plugin.next: layer 必须是不小于 1 的整数，收到 %s"):format(tostring(spec.layer)), 2)
  end
  if spec.args ~= nil and type(spec.args) ~= "table" then
    error(("plugin.next: args 必须是表，收到 %s"):format(type(spec.args)), 2)
  end

  local owned = routes[spec.name]
  if not owned or not owned[spec.plugin_id] then
    return nil, ("plugin.next: 插件 %q 没有注册过路由 %q"):format(spec.plugin_id, spec.name)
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
