-- 把装配计划一步步变成运行中的东西，并如实报告每一步的结局。
--
-- # 为什么先校验整份计划再动手
--
-- 计划是清单解析出来的，写错的一步（kind 拼错、id 为空）要在起第一个进程之前就
-- 拒绝：装到第 7 步才发现没有 kind，前 6 步已经起了进程、占了端口，而装载器不
-- 做回滚，用户拿到的是一半的包。
--
-- # 为什么启动函数从 package.loaded 取而不是 require
--
-- require 会把本文件绑死在装配那一刻的那份兄弟模块上，包换掉 mcp.client 之后
-- 装载器还在调旧的；契约也禁止 require 兄弟模块。计划里带 `deps` 时以它为准，
-- 那是装配点显式接线的口子。

local M = {}

-- 分层规则只有一处（`pack.scope`），装载器不自己算路径。取法特意晚一步：装配时装过
-- 就用装过的那一份（包换掉 `pack.scope` 之后，装载器读的就该是换后的），没装过才
-- require 一次。`pack.scope` 只回答路径和"停没停用"，没有状态，所以这一次 require
-- 不会把两份不一致的状态焊进来。
local function scope_mod(deps)
  local module = deps["pack.scope"] or package.loaded["pack.scope"]
  if module ~= nil then return module end
  local ok, loaded = pcall(require, "pack.scope")
  return ok and loaded or nil
end

-- 步骤种类 → 谁提供"装上"这个动作。
local PROVIDER = {
  plugin = { module = "plugin.protocol", entry = "start" },
  mcp = { module = "mcp.client", entry = "start" },
  skill = { module = "skills.scan", entry = "scan" },
  -- 包自己的 Lua：没有"要调的模块"，它自己就是。`module = nil` 表示不许去取模块。
  lua = { module = nil, entry = nil },
}

local SKIP, FAIL = "skip", "fail"

-- abort 是旧版 rust 里的写法，语义和 fail 一样，老清单还在用。retry 不是别名而是
-- 一种这里没有实现的行为（重试等于再起一遍进程，那该由启动函数自己负责），所以
-- 它和拼错的值一样被拒绝，而不是悄悄当成 fail 中止整次装载。
local ALIAS = { abort = "fail" }

local function fail(why)
  error(("loader.apply: %s"):format(why), 0)
end

-- host.log 还没在宿主里接上时，不该因为"想留个痕迹"而炸掉整次装载。
local function record(level, text)
  if type(host.log) == "function" then
    host.log { level = level, text = text }
  end
end

local function trim(text) return (text:gsub("^%s+", ""):gsub("%s+$", "")) end
local function slash(path) return (path:gsub("\\", "/")) end

-- 相对路径按包的目录解析：清单里写的是 `bin/ngu-delegate`，那是相对包根说的，
-- 而进程的当前目录是用户的工作区。
local function resolve(raw, base)
  local path = slash(trim(tostring(raw or "")))
  if path:match("^%a:/") or path:sub(1, 1) == "/" then return path end
  if type(base) ~= "string" or base == "" then return path end
  return slash(base):gsub("/+$", "") .. "/" .. (path:gsub("^%./", ""))
end

local function config_of(step)
  return type(step.config) == "table" and step.config or {}
end

-- 错误里要能看出是哪个包的哪一步：只说"装载失败"，用户在 60 个包的计划里查不到。
local function label(pack, index, step)
  return ("包 %q 第 %d 步 %q（%s）"):format(pack, index, tostring(step.id), tostring(step.kind))
end

-- 一步的失败策略：步骤自己写的赢，其次计划的默认值，都没写就中止（静默跳过是
-- 装载器最不该默认的行为）。
local function policy_of(step, plan)
  local config = config_of(step)
  local raw = step.on_failure or config.on_failure or plan.on_failure
  if raw == nil and type(plan.defaults) == "table" then raw = plan.defaults.on_failure end
  if raw == nil then return FAIL end
  raw = ALIAS[raw] or raw
  if raw == SKIP or raw == FAIL then return raw end
  fail(("步骤 %q 的 on_failure 只能是 skip 或 fail，收到 %q")
    :format(tostring(step.id), tostring(raw)))
end

local function validate(steps, plan)
  local policies = {}
  for index, step in ipairs(steps) do
    if type(step) ~= "table" then
      fail(("第 %d 步不是表，是 %s"):format(index, type(step)))
    end
    if not PROVIDER[step.kind] then
      fail(("第 %d 步的 kind 是 %q，只认 plugin / mcp / skill / lua")
        :format(index, tostring(step.kind)))
    end
    if type(step.id) ~= "string" or trim(step.id) == "" then
      fail(("第 %d 步（%s）没有 id"):format(index, tostring(step.kind)))
    end
    policies[index] = policy_of(step, plan)
  end
  return policies
end

local function runner_for(kind, deps)
  local entry = PROVIDER[kind]
  -- lua 步骤没有"要调的模块"：它自己就是。给它一个空表，让它能被当作"有 runner"。
  if entry.module == nil then return {} end
  local module = deps[kind] or deps[entry.module] or package.loaded[entry.module]
  if type(module) ~= "table" or type(module[entry.entry]) ~= "function" then
    return nil, ("缺 %s.%s，这一步没法装上"):format(entry.module, entry.entry)
  end
  return module
end

local function args_of(config)
  local args = {}
  if type(config.args) == "table" then
    for _, item in ipairs(config.args) do args[#args + 1] = tostring(item) end
  end
  return args
end

local function words(text)
  local out = {}
  for word in tostring(text):gmatch("%S+") do out[#out + 1] = word end
  return out
end

local function start_plugin(step, module, base)
  local config = config_of(step)
  local raw = trim((tostring(step.source or ""):gsub("^plugin:", "")))
  if raw == "" and type(config.exe) == "string" then raw = config.exe end
  if raw == "" then return nil, "source 里没有可执行文件，也没有 config.exe" end

  -- `plugin:` 也可以是一整行命令（`plugin:C:/.../python.exe plugin.py`），
  -- 和 `stdio:` 一个读法。有了它，用脚本语言写插件就不必先编译成 exe ——
  -- 而"能写一个假的来验证协议"正是这条路能不能修好的前提。
  local inline = words(raw)
  local head = inline[1] or raw
  -- 清单里写的是裸命令名吗？（"命令名"和"路径"的差别只看清单，不看解析结果）
  local bare = head:find("[/\\]") == nil
  local exe = resolve(head, base)
  local from_source = {}
  for index = 2, #inline do from_source[#from_source + 1] = inline[index] end
  -- Windows 上清单里经常写的是不带扩展名的名字（`bin/ngu-delegate`），而磁盘上
  -- 是 `ngu-delegate.exe` —— 老版本的内核会自己补 .exe，v2 没有，于是**所有进程
  -- 插件包在 Windows 上都起不来**，报"可执行文件不存在"，看起来像包缺文件。
  if not host.fs.exists(exe) and not exe:match("%.exe$") and host.os == "windows" then
    local spelled = exe .. ".exe"
    if host.fs.exists(spelled) then exe = spelled end
  end
  -- 裸命令名去 PATH 里找。
  --
  -- 包作者写 `plugin:python plugin.py` 是理所当然的，而以前这里只按"相对包目录"
  -- 解析，于是它会去找 `<包>/python`，报"可执行文件不存在" —— 那句报错看起来像
  -- 包缺文件，实际是它根本没去 PATH 里看一眼。
  --
  -- 让系统自己找（where / command -v）比自己遍历 PATH 稳，也快得多。
  if bare and not host.fs.exists(exe) then
    local found
    if host.os == "windows" then
      local r = host.proc.run { exe = "where", args = { head }, timeout = 5 }
      if type(r) == "table" and r.code == 0 and type(r.stdout) == "table" then
        found = tostring(r.stdout[1] or ""):match("^%s*(.-)%s*$")
      end
    else
      local r = host.proc.run { exe = "sh", args = { "-c", "command -v " .. head }, timeout = 5 }
      if type(r) == "table" and r.code == 0 and type(r.stdout) == "table" then
        found = tostring(r.stdout[1] or ""):match("^%s*(.-)%s*$")
      end
    end
    if type(found) == "string" and found ~= "" and host.fs.exists(found) then
      exe = slash(found)
    end
  end
  if not host.fs.exists(exe) then
    local hint = (config.build or step.build)
      and "（清单声明了 build，但装载器不编译）" or ""
    return nil, ("可执行文件 %s 不存在%s"):format(exe, hint)
  end
  return module.start {
    id = step.id, exe = exe,
    -- 显式 config.args 优先；没有就用 source 里那几个词。
    args = (#args_of(config) > 0) and args_of(config) or from_source,
    env = config.env, cwd = base,
  }
end

-- `source` 是 `stdio:python scripts/x.py` 一行命令，而清单里通常另有 `command` /
-- `args`（Windows 上 python3 要换成 python）。两者都在时以显式字段为准。
local function start_mcp(step, module, base)
  local config = config_of(step)
  local transport = config.transport
  if transport ~= nil and transport ~= "stdio" then
    return nil, ("transport %q 还没实现，目前只有 stdio"):format(tostring(transport))
  end

  local raw = tostring(step.source or "")
  raw = raw:gsub("^stdio:", ""):gsub("^npm:", ""):gsub("^url:", "")
  local parts = words(raw)
  local command = config.command or parts[1]
  if type(command) ~= "string" or trim(command) == "" then
    return nil, "不知道起什么命令：source 和 config.command 都是空的"
  end

  local args
  if type(config.args) == "table" then
    args = args_of(config)
  else
    args = {}
    for index = 2, #parts do args[#args + 1] = parts[index] end
  end
  return module.start {
    id = step.id, command = command, args = args, env = config.env, cwd = base,
  }
end

local function load_skill(step, module, base)
  local config = config_of(step)
  local raw = tostring(step.source or config.path or "")
  raw = raw:gsub("^skills?:", "")
  if trim(raw) == "" then return nil, "source 里没有技能目录" end

  local root = resolve(raw, base)
  if not host.fs.exists(root) then return nil, ("技能目录 %s 不存在"):format(root) end

  local found = module.scan { root }
  if type(found) ~= "table" or #found == 0 then
    return nil, ("%s 下没有可读的 SKILL.md"):format(root)
  end
  local names = {}
  for _, skill in ipairs(found) do
    names[#names + 1] = skill.name or skill.id
  end
  return { root = root, skills = names }
end

-- 包自己的 Lua：能让包换掉的东西**不只是工具**。
--
-- 内核里每个协作者都是通过 `package.loaded[名字]` 取的（`agent.loop` 里的 `dep()`
-- 就是它），所以"换掉 agent.loop / compact.strategy / session"在机制上一直成立 ——
-- 只是包没有入口去碰它。这一种步骤补的就是那个入口。
--
-- 两条约定：
--   * 文件必须 `return` 一张表（那就是新的模块）；
--   * `replaces` 给了才真的顶上去。不给就只是"执行一遍"，用于装配时做初始化。
--
-- 顶上去之前的那个值留着，卸载时能还回去 —— 一个装得上但撤不掉的覆盖，会让
-- 用户只能重启进程才能回到原来的行为，那不是可替换，那是单向门。
--
-- 键是 `(包名, 步骤 id)` 而不是只有 id：两个包各写一个 `id: my-strategy` 是常事
-- （清单里的 id 只在一个包里唯一），只按 id 记的话第二个包的覆盖把第一个的原始值
-- 冲掉，卸载时还原成的是"第二个替换之前"的那一份，也就是第一个包的东西 —— 而
-- 两个包都以为还干净了。
local replaced = {}

local function slot(pack, id)
  return (pack or "") .. "\0" .. (id or "")
end

local function run_lua(step, _module, base, pack)
  local raw = trim((tostring(step.source or ""):gsub("^lua:", "")))
  if raw == "" then return nil, "lua 步骤没有 source" end
  local path = resolve(raw, base)
  if not host.fs.exists(path) then return nil, ("找不到 %s"):format(path) end

  local chunk, load_err = loadfile(path)
  if not chunk then return nil, ("%s 编译不了：%s"):format(path, tostring(load_err)) end
  local ran, value = pcall(chunk)
  if not ran then return nil, ("%s 执行出错：%s"):format(path, tostring(value)) end

  local target = trim(tostring(step.replaces or ""))
  if target == "" then
    return { id = step.id, file = path }
  end
  if type(value) ~= "table" then
    return nil, ("%s 声明替换 %s，但它 return 的是 %s，不是模块表")
      :format(path, target, type(value))
  end

  replaced[slot(pack, step.id)] = { name = target, previous = package.loaded[target] }
  package.loaded[target] = value
  return { id = step.id, file = path, replaced = target }
end

local RUNNER = { plugin = start_plugin, mcp = start_mcp, skill = load_skill, lua = run_lua }

--- 把一个 lua 步骤顶上去的模块还原。返回替换掉的模块名（没替换过就是 nil）。
---
--- 卸载一个包时要调用它：留着覆盖会让"卸载了但行为还是包的"，而那种事没有报错，
--- 只有下一次启动才看得出来。
---
--- `pack` 是步骤属于哪个包：`loader.revoke` 手里有包名，原样传进来。不给就按
--- "任意包"找一个同 id 的（老调用方只给 id），找不到就返回 nil。
function M.restore(id, pack)
  local key = pack and slot(pack, id) or nil
  local one = key and replaced[key] or nil
  if type(one) ~= "table" and pack == nil then
    for candidate, value in pairs(replaced) do
      if candidate:match("\0" .. tostring(id):gsub("([^%w])", "%%%1") .. "$") then
        one, key = value, candidate
        break
      end
    end
  end
  if type(one) ~= "table" then return nil end
  package.loaded[one.name] = one.previous
  replaced[key] = nil
  return one.name
end

local function run(step, module, base, pack)
  local ok, result, err = pcall(RUNNER[step.kind], step, module, base, pack)
  if not ok then return nil, tostring(result) end
  if not result then return nil, err or "启动函数没给原因" end
  return result
end

-- 这一步装到哪一层。计划里 `scope` 是 `assembly.plan` 从清单上抄下来的（缺省 session），
-- 而认不出的值必须当场拒绝：把它当 global 会把一个"只在这段对话用"的包变成全局的，
-- 而用户再也收不回来。
local function scope_of(step, plan, scope)
  local raw = step.scope
  if raw == nil and type(plan.defaults) == "table" then raw = plan.defaults.scope end
  -- `assembly.plan` 的缺省就是 session（清单里不写 scope 的条目只影响这一段对话），
  -- 所以这里同一条缺省不是巧合，是同一个决定。
  if raw == nil then return scope and scope.SESSION or "session" end
  local known = scope == nil or raw == scope.GLOBAL or raw == scope.SESSION
  if not known then
    fail(("步骤 %q 的 scope 只能是 global 或 session，收到 %q")
      :format(tostring(step.id), tostring(raw)))
  end
  return raw
end

-- 装载的结果记进账本：哪一步、什么种类、装到哪一层。记的是"装上了"这件事本身，
-- 所以只收成功的步骤——一步失败还被记成装上了，下一次启动就少一份能对得上的记录。
--
-- 按 (层, 包) 聚合一次再写：一个包十步，每一步都写一次盘既是十次整表重编码，也会让
-- 后一步把那一步的记录盖掉（账本里一个包只有一条记录）。
local function record_group(ledger, pack, scope, steps, session)
  if type(ledger) ~= "table" or type(ledger.record) ~= "function" then return true end
  -- 没有会话 id 时，session 层根本没得记。这不是装载失败：装配本身不依赖会话，
  -- 而账本记的是"哪一步装上了"——下一轮会照着清单重新装一遍，什么都不会丢。
  -- 不这样处理的话，命令行每跑一轮都会多两条"装上了但没记上账"。
  if scope == "session" and session == nil then return true end
  local ok, entry, err = pcall(ledger.record, {
    name = pack, scope = scope, steps = steps, session = session,
  })
  if not ok then return nil, ("记不了账：%s"):format(tostring(entry)) end
  if not entry then return nil, tostring(err) end
  return true
end

-- 一个包的步骤该不该跳过。停用是"用户不要它了"，装载器是最该尊重这个决定的地方——
-- 停用了还把它起起来，用户看到的和标记说的正好相反。
-- `dir` 是包目录：全局停用标记就住在里面，不给它就只能看见会话层的标记，而一个
-- 全局停用的包会照常起起来。
local function skip_reason(scope, pack, dir, session)
  if scope == nil then return nil end
  local ok, disabled = pcall(scope.disabled, pack, dir, session)
  if not ok or not disabled then return nil end
  return ("包 %q 已停用（全局 .ngu-disabled 或本会话的停用标记），跳过"):format(pack)
end

--- 装载一份装配计划，返回每一步的结局，顺序即执行顺序。
---
--- 第二个返回值只在 abort 时给出：中止在哪一步、为什么。调用方据此决定是退出
--- 整个 `ngu apply`，还是带着已经装上的部分继续跑。
---
--- `plan.session` 是这一段对话的 id（不给就取"当前会话"）。它决定 session 层的步骤
--- 记到哪一份账本里——两个对话装同一个包、改同一个全局账本，那正是要杜绝的事。
function M.apply(plan)
  if type(plan) ~= "table" then
    fail(("plan 必须是 assembly.plan 给的表，收到 %s"):format(type(plan)))
  end

  local steps = plan.steps or plan
  if type(steps) ~= "table" then fail("plan 里没有步骤数组") end

  local pack = plan.pack or plan.name
  if type(pack) ~= "string" or pack == "" then
    pack = type(plan.manifest) == "table" and plan.manifest.name or "（未命名）"
  end
  local base = plan.pack_dir or plan.dir
  local deps = type(plan.deps) == "table" and plan.deps or {}
  local policies = validate(steps, plan)
  local scope = scope_mod(deps)
  local session = plan.session
  if session == nil and scope ~= nil then
    local ok, id = pcall(scope.session)
    if ok then session = id end
  end

  local off = skip_reason(scope, pack, base, session)
  if off then
    -- 停用不是失败：调用方要能区分"装的时候坏了"和"用户不要它"，否则一次正常跳过
    -- 会被当成装载错误打印出来。
    local row = { id = pack, ok = false, skipped = true, error = off }
    record("warn", off)
    return { row }
  end

  -- 按 (层, 包) 攒成功的步骤，装载结束再一次性记账：中途写盘会让一次 abort 留下
  -- 半包的记录，而下一次启动据此认为"这个包已经装过"。
  local groups, order = {}, {}

  local rows = {}
  for index, step in ipairs(steps) do
    local where = label(pack, index, step)
    local layer = scope_of(step, plan, scope)
    local module, missing = runner_for(step.kind, deps)
    local reason
    if module then
      local _, why = run(step, module, base, pack)
      reason = why
    else
      reason = missing
    end

    if reason then
      local row = { id = step.id, ok = false, error = ("%s 失败：%s"):format(where, reason) }
      rows[#rows + 1] = row
      record(policies[index] == SKIP and "warn" or "error", row.error)
      if policies[index] ~= SKIP then
        return rows, row.error
      end
    else
      rows[#rows + 1] = { id = step.id, ok = true, scope = layer }
      local key = layer .. "/" .. pack
      if not groups[key] then
        groups[key] = { pack = pack, scope = layer, steps = {} }
        order[#order + 1] = key
      end
      local list = groups[key].steps
      list[#list + 1] = { kind = step.kind, id = step.id, scope = layer, stage = step.stage }
    end
  end

  local ledger = package.loaded["pack.ledger"]
  for _, key in ipairs(order) do
    local group = groups[key]
    local ok, rec_err = record_group(ledger, group.pack, group.scope, group.steps, session)
    if not ok then
      -- 记不上账不该让已经起来的进程回滚（装载器不做回滚），但必须说出来：下一次
      -- 启动看不到这条记录，会把它当成没装过。
      local row = { id = group.pack, ok = false, error = ("%s 装上了但没记上账：%s")
        :format(group.pack, tostring(rec_err)) }
      rows[#rows + 1] = row
      record("error", row.error)
    end
  end
  return rows
end

return M
