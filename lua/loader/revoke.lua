-- 撤掉一个包装上的东西：把 `loader.apply` 做过的事反过来做一遍。
--
-- # 为什么装载器需要反向操作
--
-- 对话跑到一半要换包（这个包不对、换一个），而装载只会往上装：停掉一台 MCP 服务器、
-- 把它的工具从工具表里摘掉、杀掉插件进程，这些事此前只能靠重启进程。重启会连带把正在
-- 进行的对话一起丢掉，而"换包"的意图只是"这个包别用了"。
--
-- # 为什么清单要读，账本也要读
--
-- 清单说的是"这个包声明了什么"（连 stage 和 scope 都写着），账本记的是"装载那一刻
-- 真的装上了哪几步"。两条路都要：清单读不出来、或者读通了一步都没解出来的时候，账本
-- 里那几行是唯一还知道该撤哪些 id 的地方——只信清单，一个目录被改过的包就会留在后台
-- 跑着，而用户以为已经撤干净了。
--
-- # 从不抛错的落实方式
--
-- 撤到一半抛出去，调用方拿到一个异常和一堆它不知道停没停掉的东西；而
-- `{stopped, failed}` 能说清"哪一台停了、哪一条没停成"。所以每一处会抛的调用
-- （账本、装配清单、停进程、摘工具、账本里手改坏的步骤）都过 pcall 或类型检查，把原因
-- 变成 failed 里的一行。这里不放一整块兜底的 pcall：那会把内核自己的编码错误也收成
-- 一条"撤销失败"，而那种错误该在验证时露出来。
--
-- # 兄弟模块只从 deps 或 package.loaded 取
--
-- 契约禁止 require 兄弟模块：require 会把本文件焊死在装配那一刻的那份模块上，包换掉
-- `mcp.client` 之后撤销还在调旧的。`deps` 按模块全名接线（`deps["mcp.client"]`），
-- 它优先于 `package.loaded` 里那一份。

local M = {}

-- `deps` 里显式给了就用它，包括显式给 `false`（"我知道这一份没有"）：验证时把某个
-- 兄弟模块摘掉的唯一办法就是这里，`or` 会让 `false` 掉进 package.loaded 里那一份。
local function sibling(deps, name)
  if deps[name] ~= nil then return deps[name] end
  return package.loaded[name]
end

-- "本来就没在跑"和"停不掉"是两件不同的事：账本记着的东西可能在上一次进程退出时就
-- 跟着没了，那次撤销不该因此报一条失败。`mcp.client.stop` 用"没有 / 不在跑"回答前者。
local function idle(why)
  local text = tostring(why or "")
  return text:find("没有", 1, true) ~= nil or text:find("不在跑", 1, true) ~= nil
end

-- 顺带认字符串之外的 id：账本里的 id 是装载时抄下来的，手改过就可能是数字。
local function text_of(value)
  if value == nil then return "" end
  return (tostring(value):gsub("^%s+", ""):gsub("%s+$", ""))
end

-- 一个包该撤哪些 id。清单先试——它连 stage 和 scope 都写着；账本是退路，因为账本记的
-- 才是"装载那一刻真的装上了哪几步"。两条路都给不出步骤时才返回原因，由调用方决定
-- 怎么说。
local function steps_of(deps, entry)
  local read, plan = sibling(deps, "assembly.read"), sibling(deps, "assembly.plan")
  local dir = type(entry.dir) == "string" and entry.dir or ""
  local empty, broken
  if dir ~= "" and type(read) == "table" and type(plan) == "table" then
    local ok, manifest, read_err = pcall(read.read, dir)
    if not ok then
      broken = ("读不了装配清单：%s"):format(tostring(manifest))
    elseif type(manifest) == "table" then
      local fine, steps = pcall(plan.plan, manifest)
      if not fine then
        broken = ("装配清单展不开：%s"):format(tostring(steps))
      elseif #steps > 0 then
        return steps
      else
        -- 读通了但一步都没有：可能是纯外观包（`stages: []`），也可能是清单里某种写法
        -- 没被读成步骤。两种都当成"清单没给步骤"，交给账本下面再说。
        empty = true
      end
    elseif read_err ~= nil then
      -- 文件在却读不动（编码坏、没权限）：`assembly.read` 的第二个返回值正是这件事，
      -- 没有组装清单时它才不给原因。
      broken = ("读不了装配清单：%s"):format(tostring(read_err))
    end
  end
  if type(entry.steps) == "table" and #entry.steps > 0 then return entry.steps end
  -- 清单读通了、就是没有步骤：这不是失败，纯外观包本来就没什么可撤的。
  if empty then return {} end
  return {}, broken or "账本里没有 steps"
end

-- 从账本里取出这个包。"读不了账本"和"账本里没这个包"是两件事：调用方要能分清
-- "你去装啊"和"你的账本坏了"。
local function entry_of(deps, pack, session)
  local ledger = sibling(deps, "pack.ledger")
  if type(ledger) ~= "table" or type(ledger.entries) ~= "function" then
    return nil, "缺 pack.ledger.entries，读不了账本"
  end
  local ok, packs, err = pcall(ledger.entries, { session = session })
  if not ok then return nil, ("读账本时崩了：%s"):format(tostring(packs)) end
  if type(packs) ~= "table" then return nil, ("读不了账本：%s"):format(tostring(err)) end
  local entry = packs[pack]
  if type(entry) ~= "table" then return nil, "不在账本里" end
  return entry
end

-- 停一个进程。缺模块要说"缺模块"：那一条撤不掉，而它和"停不掉"不是同一个原因，
-- 混成一句会让维护的人去查进程，而问题在装配。
--
-- stop 的约定是 `true | nil, 原因`，与 `host.proc.kill` 契约里那一行相同。它返回假值
-- 而没给原因时，把假值本身报出来：那句话指向的正是要改的那一处返回值。
local function stop(deps, kind, id)
  local name = kind == "plugin" and "plugin.protocol" or "mcp.client"
  local module = sibling(deps, name)
  if type(module) ~= "table" or type(module.stop) ~= "function" then
    return nil, ("缺 %s.stop"):format(name)
  end
  local ok, done, why = pcall(module.stop, id)
  if not ok then return nil, tostring(done) end
  if done then return true end
  if why == nil then return nil, ("%s.stop 返回了 %s，没给原因"):format(name, tostring(done)) end
  return nil, tostring(why)
end

-- 摘工具。owner 是"谁注册的"，两类前缀都要摘：MCP 工具是 `mcp:<id>`，插件工具是
-- `plugin:<id>`，而一个 id 属于哪一类在旧账本里不一定写得准。返回 nil 的实现要防住，
-- 否则一次累加就把 tools 变成 nil。
local function detach(registry, owner)
  if type(registry) ~= "table" or type(registry.unregister) ~= "function" then return 0 end
  local ok, removed = pcall(registry.unregister, owner)
  if not ok then return 0 end
  return removed or 0
end

-- 插件在 `dispatch` 链上占的那一层也要撤。
--
-- 停进程只杀掉那个子进程（`plugin.protocol.stop`），`plugin.register.register` 往
-- `dispatch` 里插的那一层还挂着：链上没有"摘一层"的动作（`dispatch` 只导出
-- register / call / names / has），所以撤销做的是把 `entry.gone` 立起来，那一层
-- 从此透明（见 `plugin.register.unregister`）。不接这一步，撤掉一个包之后那条路由名
-- 仍然 `dispatch.has(name) == true`，提示词/模型仍以为有人在接，真调到它时要么落进
-- 一个死插件的跳板、要么拿到"没有可执行的 handler"。
--
-- 路由名靠 `routes_of(plugin_id)` 问出来：撤销时手里只有 id，而注册时用的
-- `plugin_id` 就是装载器起的那个 id（`loader.apply` 的 `plugin.start { id = step.id }`），
-- 两边是同一个值，所以账本不用再存一份路由表。
--
-- 返回撤掉几条和出错说明。`plugin.register` 没在装配里（纯 MCP 的环境）不是失败：
-- 那意味着这个进程里没有插件注册过路由，没什么可撤的。
local function detach_routes(deps, id)
  local register = sibling(deps, "plugin.register")
  if type(register) ~= "table" then return 0 end
  if type(register.routes_of) ~= "function" or type(register.unregister) ~= "function" then
    return 0, "plugin.register 缺 routes_of / unregister，撤不掉它在 dispatch 链上的注册"
  end
  local ok, names = pcall(register.routes_of, id)
  if not ok then
    return 0, ("问 plugin.register 要 %q 的路由表时出错：%s"):format(id, tostring(names))
  end
  if type(names) ~= "table" then return 0 end
  local gone, first_err = 0, nil
  for _, name in ipairs(names) do
    if type(name) == "string" and name ~= "" then
      -- unregister 的坏参数走 `false, 原因`，抛错走 pcall 的第二个返回值：两种都要
      -- 接住，否则"这条路由没撤掉"会被当成撤掉了。
      local ran, fine, err = pcall(register.unregister, { plugin_id = id, name = name })
      if not ran then
        first_err = first_err or ("撤 %q 的路由注册时抛错：%s"):format(name, tostring(fine))
      elseif fine == false then
        first_err = first_err or ("撤 %q 的路由注册失败：%s"):format(name, tostring(err))
      else
        gone = gone + 1
      end
    end
  end
  return gone, first_err
end

-- 一步的撤销。先摘工具再停进程：反过来的话，进程已经没了而工具还挂在表上，模型一旦
-- 调到它拿到的是一台死服务器，而不是"这个工具不存在了"。
local function revoke_one(out, step, deps, pack)
  local id, kind = text_of(step.id), text_of(step.kind)
  if id == "" then
    local why = ("有一个 %s 步骤没有 id"):format(kind ~= "" and kind or "未知")
    out.failed[#out.failed + 1] = { id = "（空）", why = why }
    return
  end
  if kind == "skill" then
    -- 技能不撤：它只是系统提示词里的一份清单（`skills.scan` 每次装配重新扫目录），
    -- 没有进程、没有工具、没有端口。撤它等于什么都不做，而报成 stop 只会造成
    -- "技能停掉了"的错觉——它在磁盘上，下一次装配照样出现。
    return
  end
  if kind == "lua" then
    -- `loader.apply` 的 lua 步骤能顶掉内核模块（`replaces: agent.loop`），顶之前把原
    -- 来的那一份存在自己的 `replaced[id]` 里，等这里还回去。以前撤销只认 mcp /
    -- plugin，于是卸掉 override-pack 之后 `compact.strategy` / `window` **仍然是包
    -- 的那一份** —— 进程里看不出任何报错，只有行为不对，而且要重启才回得来。
    --
    -- 对称性落在这里：`apply` 做的每一步，`revoke` 都得有对应的一步。`apply.restore`
    -- 只对"真的替换过"的 id 返回模块名；没替换过的 lua 步骤（只执行了一遍做初始化）
    -- 什么都不用还，那不是失败。
    local apply = sibling(deps, "loader.apply")
    if type(apply) ~= "table" or type(apply.restore) ~= "function" then
      out.failed[#out.failed + 1] = {
        id = id, why = "缺 loader.apply.restore，撤不掉这条 lua 覆盖",
      }
      return
    end
    local okr, name, restore_err = pcall(apply.restore, id, pack)
    if not okr then
      out.failed[#out.failed + 1] = { id = id, why = ("还原模块失败：%s"):format(tostring(name)) }
      return
    end
    if type(name) == "string" and name ~= "" then
      out.stopped[#out.stopped + 1] = id
    elseif restore_err ~= nil then
      out.failed[#out.failed + 1] = { id = id, why = tostring(restore_err) }
    end
    return
  end
  if kind ~= "mcp" and kind ~= "plugin" then
    out.failed[#out.failed + 1] = { id = id, why = ("认不出 kind %q，不知道撤什么"):format(kind) }
    return
  end

  local registry = sibling(deps, "tools.registry")
  out.tools = out.tools + detach(registry, "mcp:" .. id) + detach(registry, "plugin:" .. id)

  -- 插件在 dispatch 链上的注册先撤，再停进程。
  --
  -- 顺序和工具表同一条道理：进程先死、链上那一层还活着，这中间的一瞬能调到它；先
  -- 立 `gone` 再杀进程，那一层立刻变透明，任何调用都直接往下放行。mcp 不撤这一层：
  -- `plugin.register` 只管插件（mcp 的工具走工具表那条路，没有链上注册）。
  if kind == "plugin" then
    local gone, route_err = detach_routes(deps, id)
    out.routes = out.routes + gone
    if route_err then
      -- 路由没撤掉不是"撤不了这个包"：进程和工具都已经撤了，但这条要说出来 —— 否则
      -- 链上留着一个死插件的跳板，下一次调用它的路由会得到一个空结果。
      out.failed[#out.failed + 1] = { id = id, why = route_err }
    end
  end

  local done, why = stop(deps, kind, id)
  if done then
    out.stopped[#out.stopped + 1] = id
  elseif not idle(why) then
    out.failed[#out.failed + 1] = { id = id, why = why }
  end
end

--- 撤掉一个包贡献的全部东西。从不抛错。
--- opts = { pack = <包名>, session = <会话 id 或 nil>, deps = <可选，兄弟模块替身> }
--- 返回 { pack = <包名>, stopped = { <id 列表> }, tools = <摘掉几个工具>,
---        routes = <摘掉几条 dispatch 路由注册>, failed = { {id, why} } }
---
--- `session` 原样交给 `ledger.entries`：哪几层账本算数由那里回答（不传就是"当前没有
--- 会话时的可见范围"），本文件不自己拼第二份分层规则。
function M.revoke(opts)
  opts = type(opts) == "table" and opts or {}
  local pack = opts.pack
  local out = { pack = pack, stopped = {}, tools = 0, routes = 0, failed = {} }
  local deps = type(opts.deps) == "table" and opts.deps or {}

  if type(pack) ~= "string" or text_of(pack) == "" then
    out.failed[1] = { id = text_of(pack), why = "包名必须是非空字符串" }
    return out
  end

  local entry, why = entry_of(deps, pack, opts.session)
  if not entry then
    out.failed[1] = { id = pack, why = why }
    return out
  end

  local steps, why_steps = steps_of(deps, entry)
  for index, step in ipairs(steps) do
    if type(step) ~= "table" then
      out.failed[#out.failed + 1] = { id = ("#%d"):format(index), why = "账本里这一步不是表" }
    else
      revoke_one(out, step, deps, pack)
    end
  end
  -- 一步都没有不是失败（纯外观包就是 `stages: []`），但"清单也坏了、账本也没记"要说
  -- 一句：否则一次什么都没撤的调用，看起来和撤干净了完全一样。
  if #out.stopped == 0 and #out.failed == 0 and why_steps then
    out.failed[1] = { id = pack, why = why_steps }
  end
  return out
end

return M
