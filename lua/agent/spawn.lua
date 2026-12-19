-- 一次性 agent 的命令行：只算出来，不启动。
--
-- 怎么起有三种（前台等、后台作业、包里自己的 job），退出码和并发各不相同，所以
-- 起法归调用方；这里只回答"用哪条命令能跑一个干净的 agent"。

local M = {}

local WIN = host.os == "windows"

local function dir_of(path)
  local cut = path:match("^.*()[/\\]")
  return cut and path:sub(1, cut - 1)
end

-- host.proc 只给 pid、不给 exe：POSIX 能从 /proc 读回 argv[0]；Windows 上没有这个
-- 东西，只能拿内核目录（package.path 的第一项）反推安装布局和开发树。
local function exe_dirs(pid)
  local dirs = {}
  local function add(dir)
    if dir then
      dirs[#dirs + 1] = dir
    end
  end
  if not WIN then
    local raw = host.fs.read(("/proc/%d/cmdline"):format(pid))
    local argv0 = raw and raw:match("^[^%z]*")
    add(argv0 ~= nil and argv0 ~= "" and dir_of(argv0) or nil)
  end
  local kernel = (package.path or ""):match("^(.-)[/\\]%?%.lua")
  if kernel then
    local up = dir_of(kernel)
    add(kernel)
    add(up)
    for _, profile in ipairs { "debug", "release" } do
      add(up and up .. "/target/" .. profile)
    end
  end
  return dirs
end

local function resolve_exe(opts, pid)
  local given = opts.exe
  if given then
    if type(given) ~= "string" or given == "" then
      error("agent.spawn: exe 要么不给，要么给一个路径", 3)
    end
    -- 桌面版不认 --json，会开 GUI 接着父会话跑，把父对话写脏。
    if given:match("ngu%-desktop") then
      error(("agent.spawn: %q 是桌面版：它不认 --json，会接着父会话跑"):format(given), 3)
    end
    if not host.fs.exists(given) then
      error(("agent.spawn: exe %q 不存在"):format(given), 3)
    end
    return given
  end
  -- 宿主直接告诉我们自己这份 exe 在哪 —— 比从内核目录往上猜可靠得多
  -- （桌面安装形态下内核在 ~/.nguruvilu/kernel/<hash>/lua，那一带没有 ngu.exe）。
  if type(host.proc) == "table" and type(host.proc.exe) == "function" then
    local own = host.proc.exe()
    if type(own) == "string" and own ~= "" and host.fs.exists(own) then
      return own
    end
  end

  local names = WIN and { "ngu.exe" } or { "ngu.exe", "ngu" }
  local tried = {}
  for _, dir in ipairs(exe_dirs(pid)) do
    for _, name in ipairs(names) do
      local path = dir .. "/" .. name
      if host.fs.exists(path) then
        return path
      end
      tried[#tried + 1] = path
    end
  end
  error(("agent.spawn: 认不出自己的 exe（pid %s），试过 %s"):format(
    tostring(pid), table.concat(tried, ", ")), 3)
end

local function packs_value(packs, bare)
  local fallback = bare and "none" or "all"
  if packs == nil then
    return fallback
  end
  if type(packs) == "table" then
    for _, name in ipairs(packs) do
      if type(name) ~= "string" or name == "" then
        error("agent.spawn: packs 数组里只能放非空名字", 3)
      end
    end
    return #packs > 0 and table.concat(packs, ",") or fallback
  end
  if type(packs) ~= "string" or packs == "" then
    error("agent.spawn: packs 是 all / none / 逗号分隔的名字，或者名字数组", 3)
  end
  return packs
end

-- host.env 宿主还没装，先读 os 那一份，装上了自动改用契约里的那个。
local getenv = host.env or os.getenv

-- host.proc.spawn 的 env 是 {key, value} 有序对，不是字典；没列的变量子进程照常继承。
local function env_list()
  local env = {}
  local function set(key, value)
    if value and value ~= "" then
      env[#env + 1] = { key, value }
    end
  end
  -- 子会话得落在同一个 home，父进程才能用 session.read 把它读回来。
  set("NGU_HOME", host.home)
  -- 开发树里 Lua 源码在仓库而不在 exe 旁边，不给 NGU_LUA 子进程找不到内核。
  set("NGU_LUA", getenv("NGU_LUA"))
  -- 深度只能从环境带下去：一个包能派出的层级数不写在这里就是无界的。
  set("NGU_DEPTH", tostring((tonumber(getenv("NGU_DEPTH") or "") or 0) + 1))
  -- 身份变量**不许继承**。子进程继承环境 → 会带着父的 NGU_PINNED / NGU_SESSION /
  -- NGU_WORKER / NGU_FRONT_ADDR —— 那等于"父对话的另一份进程"，不是干净的 agent。
  -- 直接往表里加空值：`set()` 会跳过空串，那反而清不掉。
  for _, name in ipairs { "NGU_PINNED", "NGU_SESSION", "NGU_WORKER", "NGU_FRONT_ADDR" } do
    env[#env + 1] = { name, "" }
  end
  -- 告诉它"你是子代理"：session.new 会把 delegate:true 写进 header，
  -- 于是它不会出现在人的对话列表里。
  set("NGU_SUBAGENT", "1")
  return env
end

function M.spawn(opts)
  if type(opts) ~= "table" then
    error("agent.spawn: 参数必须是一张表 { prompt, cwd, packs, bare }", 2)
  end
  if type(opts.model) ~= "nil" and opts.model ~= nil then
    if type(opts.model) ~= "string" or opts.model == "" then
      error("agent.spawn: model 要么不给（跟全局设置一样），要么给一个名字", 2)
    end
  end
  if opts.provider ~= nil and (type(opts.provider) ~= "string" or opts.provider == "") then
    error("agent.spawn: provider 要么不给（跟当前路由一样），要么给一个名字", 2)
  end
  -- 深度上限（settings.subagent_max_depth）：NGU_DEPTH 是父链深度，再派就是 +1。
  local depth = tonumber(getenv("NGU_DEPTH") or "") or 0
  local store = package.loaded["settings"]
  if type(store) == "table" and type(store.read) == "function" then
    local okd, limit = pcall(store.read, "subagent_max_depth")
    local cap = okd and tonumber(limit) or nil
    if cap and cap > 0 and depth >= cap then
      error(("agent.spawn: 子代理深度上限 %d（当前深度 %d），不再往下派"):format(cap, depth), 2)
    end
  end
  if type(opts.prompt) ~= "string" or opts.prompt == "" then
    error("agent.spawn: 需要 prompt（它就是这个 agent 的全部任务）", 2)
  end
  local cwd = opts.cwd
  if cwd ~= nil then
    if type(cwd) ~= "string" or cwd == "" then
      error("agent.spawn: cwd 要么不给（继承当前目录），要么给一个路径", 2)
    end
    if not host.fs.exists(cwd) then
      error(("agent.spawn: cwd %q 不存在"):format(cwd), 2)
    end
  end

  local bare = opts.bare ~= false
  local args = { "--json", "--new-session" }
  if bare then
    args[#args + 1] = "--bare"
  end
  args[#args + 1] = "--packs"
  args[#args + 1] = packs_value(opts.packs, bare)
  if cwd then
    args[#args + 1] = "--cwd"
    args[#args + 1] = cwd
  end
  -- 子代理换模型：CLI 早就有 `--model <名字>`（flags.model → settings_for 的覆盖层）。
  if type(opts.model) == "string" and opts.model ~= "" then
    args[#args + 1] = "--model"
    args[#args + 1] = opts.model
  end
  -- 换供应商：`--provider <id>` 以前在 args.lua 里解析了但 settings_for 没读，现在接线了。
  if type(opts.provider) == "string" and opts.provider ~= "" then
    args[#args + 1] = "--provider"
    args[#args + 1] = opts.provider
  end
  args[#args + 1] = "-p"
  args[#args + 1] = opts.prompt

  return { exe = resolve_exe(opts, host.proc.pid()), args = args, env = env_list() }
end

return M
