-- `ngu pack` —— 安装、列出、停用、启用一个包，并且说清"在哪一层"。
--
-- # 为什么这条命令必须存在
--
-- 分层是内核的行为，但如果外部没有任何入口说"这一层"，那分层就只存在于库里：
-- 用户只能改全局那一份，而"某个包只在这段对话里停用"这件事一次都做不到。整条
-- 隔离链路的第一处用户接触点就是这里。
--
-- # 为什么 --session 单独一个开关
--
-- `state.session.current` 只有进程里跑着一段对话时才成立。而这条命令最常用的场景
-- 恰恰是从终端去改某一段特定的对话：那时没有"当前会话"，只有用户手里的那个 id。
-- 所以显式给 id 的路必须存在，否则会话层永远只能由对话自己改。

local M = {}

local function trim(text) return (tostring(text):gsub("^%s+", ""):gsub("%s+$", "")) end
local function out(text) io.stdout:write(text, "\n") end

local function need(name)
  local module = package.loaded[name]
  if module == nil then
    local ok, loaded = pcall(require, name)
    if not ok then error(("cli.pack: 内核缺少模块 %q"):format(name), 0) end
    module = loaded
  end
  return module
end

-- 会话 id 从哪来，按优先级：`--session` > 环境里的 `NGU_SESSION` > `state` 里正在跑的
-- 那一段。三者都空就是"没有会话"，会话层的事一律拒绝，而不是退回全局层。
local function session_of(flags)
  local given = flags.session
  if type(given) == "table" then given = given[#given] end
  if type(given) == "string" and trim(given) ~= "" then return trim(given) end
  local env = type(host.env) == "function" and host.env("NGU_SESSION") or nil
  if type(env) == "string" and trim(env) ~= "" then return trim(env) end
  local ok, id = pcall(need("pack.scope").session)
  if ok and type(id) == "string" then return id end
end

local function scope_of(flags)
  local given = flags.scope
  if type(given) == "table" then given = given[#given] end
  if type(given) ~= "string" or trim(given) == "" then return "global" end
  given = trim(given)
  if given ~= "global" and given ~= "session" then
    return nil, ("--scope 只能是 global 或 session，收到 %q"):format(given)
  end
  return given
end

-- 每一行都带层和停用状态：一张只写名字的清单答不了"我在这段对话里能不能用它"。
local function list(flags)
  local ledger = need("pack.ledger")
  local records, err = ledger.list { session = session_of(flags) }
  if not records then return nil, err end
  if #records == 0 then
    out("(一个包都没装)")
    return true
  end
  for _, pack in ipairs(records) do
    out(("%-28s %-10s %-8s %s"):format(
      pack.name .. "@" .. pack.version,
      pack.scope,
      pack.disabled and "disabled" or "enabled",
      ("%d 个文件"):format(pack.files)))
  end
  return true
end

local function install(flags, args)
  local dir = args[1]
  if type(dir) ~= "string" or trim(dir) == "" then
    return nil, "用法：ngu pack install <目录> [--scope global|session] [--session <id>]"
  end
  local scope, scope_err = scope_of(flags)
  if not scope then return nil, scope_err end
  local pack, err = need("pack.install").install {
    dir = trim(dir), scope = scope, session = session_of(flags), as = flags.as,
  }
  if not pack then return nil, err end
  out(("装上 %s@%s（%s 层，%d 个文件）")
    :format(pack.name, pack.version, pack.scope, #pack.files))
  return true
end

local function set_state(flags, args, enable)
  local id = args[1]
  if type(id) ~= "string" or trim(id) == "" then
    return nil, ("用法：ngu pack %s <包名> [--scope global|session] [--session <id>]")
      :format(enable and "enable" or "disable")
  end
  local scope, scope_err = scope_of(flags)
  if not scope then return nil, scope_err end
  local session = session_of(flags)
  if scope == "session" and not session then
    return nil, "要在会话层操作，得给 --session <id>（或在一个正在跑的对话里）"
  end
  local ok, err = need("pack.uninstall").uninstall(trim(id), {
    scope = scope, session = session, enable = enable,
  })
  if not ok then return nil, err end
  out(("%s %s（%s 层%s）"):format(
    enable and "启用" or "停用", trim(id), scope,
    scope == "session" and ("，会话 " .. tostring(session)) or ""))
  return true
end

--- `ngu pack <子命令> [...]`。返回退出码。
function M.run(args, flags)
  args = type(args) == "table" and args or {}
  flags = type(flags) == "table" and flags or {}
  local what = args[1]
  local rest = {}
  for index = 2, #args do rest[#rest + 1] = args[index] end

  local handler
  if what == "bundle" or what == "b" then
    -- 装一份整合包：清单里声明的包逐个装（幂等），系统依赖按声明提供。
    handler = function()
      local source = rest[1]
      if type(source) ~= "string" or trim(source) == "" then
        return nil, "用法：ngu pack bundle <清单文件|URL>"
      end
      local okb, report = pcall(need("pack.bundle").install,
        { source = trim(source), scope = scope_of(flags) })
      if not okb then return nil, tostring(report) end
      if not report then return nil, tostring(report) end
      for _, line in ipairs(need("pack.bundle").summary(report)) do out(line) end
      if (report.failed or 0) > 0 then return nil, ("有 %d 条没装上"):format(report.failed) end
      return true
    end
  elseif what == "bundles" then
    handler = function()
      local listb = need("pack.bundle").list()
      if #listb == 0 then out("(还没装过整合包)"); return true end
      for _, one in ipairs(listb) do
        out(("%-24s %-8s %s  %d 个包"):format(
          tostring(one.name), tostring(one.version or ""), tostring(one.installed_at or ""),
          #(one.packs or {})))
      end
      return true
    end
  elseif what == nil or what == "list" or what == "ls" then
    handler = function() return list(flags) end
  elseif what == "install" or what == "add" then
    handler = function() return install(flags, rest) end
  elseif what == "disable" or what == "uninstall" then
    handler = function() return set_state(flags, rest, false) end
  elseif what == "enable" then
    handler = function() return set_state(flags, rest, true) end
  else
    io.stderr:write(("cli.pack: 认不出子命令 %q（可用：list / install / disable / enable / bundle / bundles）")
      :format(tostring(what)), "\n")
    return 2
  end

  local ok, result, err = pcall(handler)
  if not ok then
    io.stderr:write(tostring(result), "\n")
    return 1
  end
  if not result then
    io.stderr:write(tostring(err), "\n")
    return 1
  end
  return 0
end

return M
