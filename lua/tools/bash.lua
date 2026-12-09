-- bash 工具：跑一条命令，把 stdout 和 stderr 一起带回来。
--
-- 用 `host.proc.run` 而不是 spawn + wait：那条路要回调，而回调在 Lua 阻塞期间
-- 收不到（pump 线程得拿 Lua 状态锁，锁正被阻塞的调用握着）。`run` 在宿主里
-- 收完两路输出再一起交回来，是这个形状唯一能work的做法。

local M = {}

local DEFAULT_TIMEOUT = 120

-- 溢出关掉时的最后一道闸：一个不承认被截短的记录会让人以为那就是全部，所以
-- 到这一步也要说出来。打开溢出时轮不到它——那时输出去文件里了。
local MAX_OUTPUT = 30000

-- Git Bash 优先：模型写的命令是按 POSIX 给的，cmd 连 `ls` 都没有。
local GIT_BASH = {
  "C:/Program Files/Git/bin/bash.exe",
  "C:/Program Files (x86)/Git/bin/bash.exe",
  "C:/Program Files/Git/usr/bin/bash.exe",
}

local shell

local function resolve()
  if shell then
    return shell
  end
  if host.os == "windows" then
    for _, path in ipairs(GIT_BASH) do
      if host.fs.exists(path) then
        shell = { exe = path, kind = "sh" }
        return shell
      end
    end
    shell = { exe = "cmd.exe", kind = "cmd" }
  else
    shell = { exe = "sh", kind = "sh" }
  end
  return shell
end

-- 两种单位都认：`timeout` 是秒，旧调用方写的 `timeout_ms` 是毫秒。
local function seconds_of(args)
  local raw = args.timeout
  if type(raw) ~= "number" and type(args.timeout_ms) == "number" then
    raw = args.timeout_ms / 1000
  end
  if type(raw) ~= "number" or raw <= 0 then
    return DEFAULT_TIMEOUT
  end
  return math.max(1, math.floor(raw + 0.5))
end

local function argv_for(spec, command)
  if spec.kind == "sh" then
    return { "-c", command }
  end
  return { "/d", "/s", "/c", command }
end

-- 溢出。找不到 tools.spill（被删了、或者这个宿主没装内核）就原样返回：
-- 一次溢出失败不该让一条命令的结果丢掉，而原文始终还在手上。
local function spilled(text, ctx)
  local module = package.loaded["tools.spill"]
  if module == nil then
    local ok, loaded = pcall(require, "tools.spill")
    module = ok and loaded or nil
  end
  if type(module) ~= "table" or type(module.spill) ~= "function" then
    return text, nil
  end
  local called, folded, path = pcall(module.spill, text, "bash", ctx)
  if not called or type(folded) ~= "string" then
    return text, nil
  end
  return folded, path
end

--- 跑一条命令。`ctx` 是可选的，带上它才能读到 `tool_output` 那组设置。
function M.run(args, ctx)
  if type(args) ~= "table" or type(args.command) ~= "string" or args.command == "" then
    return { ok = false, text = "bash: 需要 { command = \"...\" }" }
  end

  local spec = resolve()
  local limit = seconds_of(args)

  local result, err = host.proc.run {
    exe = spec.exe,
    args = argv_for(spec, args.command),
    cwd = args.cwd,
    timeout = limit,
  }
  if not result then
    return { ok = false, text = ("bash: 跑不起来 %s：%s"):format(spec.exe, tostring(err)) }
  end
  -- 宿主在等待里看见了停止键，把进程树杀了。这不是命令失败（模型不该以为自己
  -- 写错了命令），而是"人按了停止"，所以文字要这么说，并且把已经收到的输出带上：
  -- 卡住之前打到哪儿，是事后唯一能看的东西。
  if result.cancelled then
    local sofar = {}
    for _, line in ipairs(result.stdout or {}) do sofar[#sofar + 1] = line end
    for _, line in ipairs(result.stderr or {}) do sofar[#sofar + 1] = line end
    local tail = #sofar > 0 and ("\n已产生的输出：\n" .. table.concat(sofar, "\n")) or ""
    return { ok = false, text = ("这条命令被用户停掉了，进程树已经杀掉。%s"):format(tail) }
  end

  local parts = {}
  for _, line in ipairs(result.stdout or {}) do
    parts[#parts + 1] = line
  end
  for _, line in ipairs(result.stderr or {}) do
    parts[#parts + 1] = line
  end
  local combined = table.concat(parts, "\n")
  local code = result.code or -1

  local text
  if code == 0 then
    text = ("exit code: 0\n%s"):format(combined)
  else
    text = ("exit code: %d\n%s\n(shell: %s)"):format(code, combined, spec.exe)
  end

  -- 先溢出再截断：顺序颠倒的话，溢出拿到的是已经被砍到 30000 的那份，
  -- 文件里存的就不是完整输出，"要细节就去 read 那个文件"这句话就成了空话。
  local folded, path = spilled(text, ctx)
  if path then
    return { ok = code == 0, text = folded }
  end

  -- 溢出关掉或者写盘失败时的最后一道闸。截断必须说出来：一个不承认被截短的
  -- 记录，读的人会以为那就是全部。
  if #combined > MAX_OUTPUT then
    text = ("exit code: %d\n%s\n… 输出被截断：完整 %d 字符，只给了前 %d\n(shell: %s)")
      :format(code, combined:sub(1, MAX_OUTPUT), #combined, MAX_OUTPUT, spec.exe)
  end
  return { ok = code == 0, text = text }
end

M.def = {
  name = "bash",
  description = "跑一条 shell 命令，返回退出码和 stdout+stderr。超时会杀掉整棵进程树。",
  schema = {
    type = "object",
    properties = {
      command = { type = "string", description = "要跑的命令" },
      cwd = { type = "string", description = "在哪个目录里跑，不传就用当前目录" },
      timeout = { type = "integer", description = "超时秒数，默认 120" },
    },
    required = { "command" },
  },
  -- ctx 必须往下带：溢出阈值在 `tool_output` 里，不传 ctx 就只能读到兜底默认值，
  -- 于是 `enabled = false` 这句话在 bash 这条路上永远不生效。
  handler = function(args, ctx)
    return M.run(args, ctx)
  end,
}

return M
