-- `pack` 工具：模型自己改这段对话看得见的包。
--
-- # 为什么这件事必须由模型能做
--
-- 包装载以前是"用户在终端里敲一次、下次对话才生效"。而一段对话里最需要换包的
-- 时刻，恰恰是模型自己发现"我缺一个工具"的那一刻 —— 那时候用户不在键盘前。
-- 让模型能自己装/撤包，是"包能改变一切"这句话里最直接的那一半。
--
-- # 为什么要立刻 bump 代际号
--
-- `agent.loop` 在**每一步**开头比较代际号，变了才重算工具表和系统提示词。所以
-- 这里改完包必须 bump：不 bump，模型要等到下一次对话才看得见自己刚装的东西，
-- 而那看起来像"装了不生效"。
--
-- # 为什么 -p 模式边界是"这段对话"
--
-- 账本分全局层和会话层（`pack.scope`）。这里一律按当前会话操作：模型改的是
-- 自己这段对话，不该顺手改掉别人的。

local M = {}

local function trim(text)
  return (tostring(text or ""):gsub("^%s+", ""):gsub("%s+$", ""))
end

-- 失败必须是一张带 ok=false 的表，不是一句字符串：注册表把"纯字符串"当成成功
-- （`registry.lua` 的 shape：字符串 = 正文，ok 缺省为 true），于是模型看到的
-- 是一条 ok=true 的 tool_result —— 它不知道自己没办成事，而 UI 上还打 ✅。
-- 同样是"返回一句话"，形状差一个 ok 字段，语义就反了。
local function fail(text)
  return { ok = false, text = text }
end

local function done(text)
  return { ok = true, text = text }
end

local function module(name)
  local found = package.loaded[name]
  if type(found) == "table" then return found end
  local ok, loaded = pcall(require, name)
  return ok and type(loaded) == "table" and loaded or nil
end

-- 当前是哪一段对话。取不到就当作"只看全局层"——那比猜一个 id 安全。
local function session()
  local scope = module("pack.scope")
  if scope and type(scope.session) == "function" then
    local ok, id = pcall(scope.session)
    if ok and type(id) == "string" and id ~= "" then return id end
  end
  local env = type(host.env) == "function" and host.env("NGU_SESSION") or nil
  return type(env) == "string" and env or nil
end

local function registry()
  local tools = package.loaded["tools"] or package.loaded["tools.registry"]
  if type(tools) ~= "table" or type(tools.register) ~= "function" then
    return nil, "没有工具表：这段对话不是从一个 agent 循环里跑起来的"
  end
  return tools
end

local function list(id)
  local ledger = module("pack.ledger")
  if not ledger then return "读不了账本：pack.ledger 没加载" end
  local ok, records = pcall(ledger.list, { session = id })
  if not ok or type(records) ~= "table" then
    return ("读不了账本：%s"):format(tostring(records))
  end
  if #records == 0 then
    return "这段对话一个包都没有。装上之后模型才会有包贡献的工具。"
  end
  local lines = { ("这段对话看得见 %d 个包："):format(#records) }
  for _, one in ipairs(records) do
    lines[#lines + 1] = ("%-28s %-8s %-9s %s"):format(
      tostring(one.name) .. "@" .. tostring(one.version or ""),
      tostring(one.scope or ""),
      one.disabled and "停用" or "启用",
      tostring(one.dir or ""))
  end
  return table.concat(lines, "\n")
end

-- 装：把这段对话的包重新装一遍（幂等——已经在跑的服务器不会起第二遍）。
local function load(name, id)
  local packs = module("pack.load")
  local tools, bad = registry()
  if not packs then return nil, "pack.load 没加载，装不了包" end
  if not tools then return nil, bad end

  local report = packs.load { registry = tools, session = id }
  packs.bump()
  local lines = packs.summary(report)
  if #lines == 0 then lines[1] = "没有要装的包" end
  if name ~= "" then
    lines[#lines + 1] = ("（只装了账本里现有的包；要新增请用 `ngu pack install`）")
  end
  return table.concat(lines, "\n")
end

-- 撤：停掉这个包起的服务器，并摘掉它注册的工具。
local function unload(name, id)
  if name == "" then return nil, "要撤哪个包？给 name" end
  local revoke = module("loader.revoke")
  local packs = module("pack.load")
  if not revoke then return nil, "loader.revoke 没加载，撤不了包" end
  local report = revoke.revoke { pack = name, session = id }
  if packs then packs.bump() end

  local lines = { ("撤掉 %s：停了 %d 个，摘了 %d 个工具")
    :format(name, #(report.stopped or {}), report.tools or 0) }
  for _, one in ipairs(report.failed or {}) do
    lines[#lines + 1] = ("  %s 失败：%s"):format(tostring(one.id), tostring(one.why))
  end
  return table.concat(lines, "\n")
end

--- `pack` 工具的处理函数。参数 `{action, name}`。
---
--- 从不抛错（顶层 pcall 兜住）：工具炸掉会变成一条模型看不懂的 tool_result，而它
--- 需要的是"为什么没成"。成功/失败由返回表里的 `ok` 说清楚（见上面 fail/done）。
function M.pack(args)
  args = type(args) == "table" and args or {}
  local action = trim(args.action or "list"):lower()
  local name = trim(args.name)
  local id = session()

  if action == "list" or action == "ls" then
    return done(list(id))
  end
  if action == "load" or action == "install" then
    local ok, text, why = pcall(load, name, id)
    if not ok then return fail("装包时抛错：" .. tostring(text)) end
    -- load 的第二种失败是 `return nil, "为什么"`（没加载 pack.load 之类）。
    if text == nil then return fail("装包失败：" .. tostring(why or "没有原因")) end
    return done(text)
  end
  if action == "unload" or action == "disable" then
    -- 缺 name 是最常见的误用（schema 只把 action 标成必填）：说清楚缺的是哪个参数，
    -- 模型下一轮就能自己补上。
    if name == "" then return fail("撤包要带 name：pack { action = \"unload\", name = \"包名\" }") end
    local ok, text, why = pcall(unload, name, id)
    if not ok then return fail("撤包时抛错：" .. tostring(text)) end
    if text == nil then return fail("撤包失败：" .. tostring(why or "没有原因")) end
    return done(text)
  end
  return fail(("认不出 action %q（可用：list / load / unload）"):format(action))
end

return M
