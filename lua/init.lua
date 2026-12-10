-- 内核入口。唯一的装配点。
--
-- 这里只做三件事：按顺序 require 每个模块、把它们挂到一张表上、调用 cli.main。
-- 具体做什么在每个模块自己的文件里。

local M = {}

-- 模块按依赖顺序列：靠前的被靠后的依赖。
local ORDER = {
  "dispatch",
  "state",
  "message",
  "settings",
  "window",
  "llm",
  "session",
  "session.new",
  "session.append",
  "session.read",
  "session.list",
  "session.search",
  "llm.wire",
  "llm.sse",
  "llm.toolcalls",
  "llm.provider",
  "llm.providers",
  "llm.models",
  "tools.registry",
  "tools.builtin",
  "tools.read",
  "tools.write",
  "tools.edit",
  "tools.bash",
  "tools.read_skill",
  "tools.jobs",
  -- `compact.estimate` 排在判定前面：切点按 token 算，没有它 plan 一步都算不出来。
  "compact.estimate",
  -- 剪枝：不叫模型、可逆，排在摘要前面（便宜的先做）。
  "compact.prune",
  "compact.plan",
  "compact.summary",
  "compact.apply",
  -- 策略层：零件（判定/切分/摘要/应用）之上的那条流水线。包换掉它就是换整套
  -- 压缩做法；只换零件的话换 `compact.summary` 或 `compact.plan` 就够。
  "compact.strategy",
  -- 压缩记录：把"这段被压成了这条摘要"写进会话文件，加载时重放折叠。
  "compact.record",
  "context.build",
  "context.budget",
  "context.sources",
  "agent",
  "agent.loop",
  "agent.step",
  "agent.renew",
  "agent.spawn",
  "mcp.client",
  "mcp.tools",
  "plugin.protocol",
  "plugin.register",
  "assembly.read",
  "assembly.plan",
  "loader.apply",
  -- 装载的反向操作：对话中途换包时要把服务器停了、工具摘了。
  "loader.revoke",
  "pack.manifest",
  -- `pack.scope` 排在账本前面：账本 require 它，"分层规则只有一处"这句话要成立，
  -- 它就必须先装好。
  "pack.scope",
  "pack.install",
  "pack.uninstall",
  "pack.ledger",
  "pack.content",
  -- 整合包：一份清单声明"这套要哪些包"，一条命令全装。
  "pack.bundle",
  -- `pack.load` 排在账本和装配之后：它要做的就是"账本 → 装配 → 装载"，三个依赖
  -- 都在它前面。放这里而不是在 `cli.main` 里 require，是因为对话中途换包要能按
  -- 名字取到它（包集合的代际号也住在它里面）。
  "pack.load",
  "skills.scan",
  "skills.prompt",
  "compat.claude",
  "cli.args",
  "cli.render",
  "cli.doctor",
  "cli.config",
  "cli.pack",
  "cli.run",
  "cli.main",
}

--- 按顺序加载每个模块，缺一个就报是哪一个。
function M.load()
  local kernel = {}
  for _, name in ipairs(ORDER) do
    local ok, module = pcall(require, name)
    if not ok then
      error(("内核缺少模块 %q：%s"):format(name, tostring(module)), 0)
    end
    kernel[name] = module
  end
  return kernel
end

--- 打印一句能证明 Lua 5.5 真的跑起来了。
function M.version()
  local vm = rawget(_G, "_VERSION") or "Lua（未知版本）"
  return ("ngu 0.1.0 / %s / %s-%s"):format(vm, host.os, host.arch)
end

local argv = arg or {}

if argv[1] == "--version" or argv[1] == "-v" then
  print(M.version())
  return
end

-- `--script <文件>` 直接跑一个脚本，跳过装配。
--
-- 装到一半的内核缺模块，而验证一个 host 函数不需要整个内核在。
if argv[1] == "--script" and argv[2] then
  local chunk, err = loadfile(argv[2])
  if not chunk then
    io.stderr:write(tostring(err))
    io.stderr:write("\n")
    return
  end
  local ok, result = pcall(chunk)
  if not ok then
    io.stderr:write(tostring(result))
    io.stderr:write("\n")
    os.exit(1)
  end
  return
end

local ok, kernel = pcall(M.load)
if not ok then
  io.stderr:write(tostring(kernel))
  io.stderr:write("\n")
  os.exit(1)
end

kernel["cli.main"].run(argv)
