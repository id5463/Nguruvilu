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

-- 按字符算而不是按字节：中文输出按字节算长度要乘三，而 MAX_OUTPUT 是"给模型看
-- 多少字"的预算，不是字节预算。
local function width(text)
  return utf8.len(text) or #text
end

-- 前 limit 个字符，切在字符边界上（原因见下面截断那段注释）。
local function prefix(text, limit)
  if limit <= 0 then return "" end
  if utf8.len(text) == nil then
    -- 不是合法 UTF-8（宿主已经尽力解码过，但 lossy 之外还可能有残留）：按字节切，
    -- 比在这里抛错好 —— 能看的部分仍然有用。
    return text:sub(1, limit)
  end
  local at = utf8.offset(text, limit + 1)
  if not at then return text end
  return text:sub(1, at - 1)
end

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
--
-- 为什么要 `math.tointeger` 而不是 `math.floor`：`1/0`、`1e300`、`0/0` 都能过
-- `raw <= 0` 这道门（nan 比较恒假、inf 大于 0），再 `math.floor` 出来还是浮点，
-- 交给宿主 `u64` 参数时直接抛 "error converting Lua number to u64 (out of range)"
-- —— 一个超时参数写错该回一句"timeout 不是有效秒数"，不该把整条 tool_result 崩掉。
-- 上限一天：模型写 `timeout = 10^9` 时，语意是"永远等"，而一次工具调用把回合
-- 卡一整天是比超时更糟的失败。
local MAX_TIMEOUT = 86400

local function seconds_of(args)
  local raw = args.timeout
  if type(raw) ~= "number" and type(args.timeout_ms) == "number" then
    raw = args.timeout_ms / 1000
  end
  if type(raw) ~= "number" or raw <= 0 then
    return DEFAULT_TIMEOUT
  end
  -- nan（`0/0`）在这里落回默认：比较恒假，`raw <= 0` 抓不住它。
  if raw ~= raw then return DEFAULT_TIMEOUT end
  if raw >= MAX_TIMEOUT then return MAX_TIMEOUT end
  local seconds = math.tointeger(math.floor(raw + 0.5))
  if not seconds or seconds < 1 then return 1 end
  return seconds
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

-- 宿主在等待超时后返回的是 `nil, "timeout waiting for pid N; it is still running"`，
-- 并且**不会**替调用方杀掉那个进程。以前的处理是把它当作"bash: 跑不起来"直接返回：
-- 于是模型读到一句像"命令没跑起来"的话（它其实已经跑了一段），进程树还在机器上
-- 转（`sleep 30` 会真的睡满 30 秒），而已经产生的输出全丢了 —— 那些输出正是
-- "卡在哪一步"唯一能看的东西。
-- 这里把超时那一支真正收尾：解析 pid、按进程树杀（只杀壳会留下 sleep 这种孙子辈
-- 握着管道）、把缓冲的输出取回来、文字里说清"超时了，已杀掉"，而不是"跑不起来"。
local function timeout_of(err)
  local text = tostring(err or "")
  local pid = text:match("pid%s+(%d+)")
  if not pid then
    return nil
  end
  return tonumber(pid), text
end

local function sofar_text(result)
  local lines = {}
  for _, line in ipairs(result and result.stdout or {}) do lines[#lines + 1] = line end
  for _, line in ipairs(result and result.stderr or {}) do lines[#lines + 1] = line end
  return table.concat(lines, "\n")
end

--- 跑一条命令。`ctx` 是可选的，带上它才能读到 `tool_output` 那组设置。
function M.run(args, ctx)
  if type(args) ~= "table" or type(args.command) ~= "string" or args.command == "" then
    return { ok = false, text = "bash: 需要 { command = \"...\" }" }
  end

  -- cwd 的三种写错，以前都是宿主的一句原话（`os error 123` / `267`）：
  --   · 空串 —— 语义上就是"没给"，走当前目录；直接交下去会拼出一个空目录名。
  --   · 不存在 —— `目录名称无效` 读不出"你拼错了哪一段"。
  --   · 是个文件 —— 同上一句，而真相是"你给的是文件，不是目录"。
  -- 这三条都在启动进程之前，一句话就能说清，也省掉一次起进程失败。
  local cwd = args.cwd
  if type(cwd) ~= "string" or cwd == "" then
    cwd = nil
  else
    local exists = type(host.fs.exists) == "function" and host.fs.exists(cwd)
    if not exists then
      return { ok = false, text = ("bash: cwd %s 不存在（相对路径是相对进程当前目录的）。"):format(cwd) }
    end
    if type(host.fs.list) == "function" then
      local listed, entries = pcall(host.fs.list, cwd)
      if not (listed and type(entries) == "table") then
        return { ok = false, text = ("bash: cwd %s 是一个文件，不是目录。"):format(cwd) }
      end
    end
  end

  local spec = resolve()
  local limit = seconds_of(args)

  local result, err = host.proc.run {
    exe = spec.exe,
    args = argv_for(spec, args.command),
    cwd = cwd,
    timeout = limit,
  }
  if not result then
    local pid = timeout_of(err)
    if pid then
      -- 树一起杀：bash 起的 `sleep` 是孙子辈，只杀壳会让它继续握着管道。
      local killed, kill_err = host.proc.kill(pid, true)
      -- take_output 可能没有（别的宿主）或拿不到：拿输出只是锦上添花，不该让它抛错。
      local leftover = nil
      if host.proc.take_output then
        local got, out = pcall(host.proc.take_output, pid)
        if got then leftover = out end
      end
      local extra = sofar_text(leftover)
      local cut = ("bash: 超时 %d 秒，已结束进程树（pid %d）。"):format(limit, pid)
      if not killed then
        cut = cut .. ("（kill 没成功：%s）"):format(tostring(kill_err))
      end
      if extra ~= "" then
        cut = cut .. "\n卡住之前已经打出的：\n" .. extra
      else
        cut = cut .. "它在这之前没有输出。"
      end
      cut = cut .. ("\n(shell: %s)"):format(spec.exe)
      -- 超时是失败（ok=false）：模型该知道这条命令没跑完；但文字读起来是"超时"，
      -- 不是"你写错了命令"——两者的下一步动作完全不同。
      return { ok = false, text = cut }
    end
    return { ok = false, text = ("bash: 跑不起来 %s：%s"):format(spec.exe, tostring(err)) }
  end
  -- 宿主在等待里看见了停止键，把进程树杀了。这不是命令失败（模型不该以为自己
  -- 写错了命令），而是"人按了停止"，所以文字要这么说，并且把已经收到的输出带上：
  -- 卡住之前打到哪儿，是事后唯一能看的东西。
  if result.cancelled then
    local seen = sofar_text(result)
    local tail = seen ~= "" and ("\n已产生的输出：\n" .. seen) or ""
    return { ok = false, text = ("这条命令被用户停掉了，进程树已经杀掉。" .. tail) }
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
  --
  -- 切在字符边界上：`sub(1, MAX_OUTPUT)` 是按字节切的，中文输出几乎必然被切进
  -- 多字节序列 —— 实测 4000 行中文（99999 字符）留下 9616 个孤立的续字节，
  -- 模型手上就是一段乱码，而且这段乱码还会进历史。
  if width(combined) > MAX_OUTPUT then
    local shown = prefix(combined, MAX_OUTPUT)
    text = ("exit code: %d\n%s\n… 输出被截断：完整 %d 字符，只给了前 %d 字符，后面的 %d 字符没显示\n(shell: %s)")
      :format(code, shown, width(combined), width(shown), width(combined) - width(shown), spec.exe)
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
