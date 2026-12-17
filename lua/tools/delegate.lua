-- `delegate` 工具：把一个能独立说清的任务派给一个干净的子进程，立刻返回。
--
-- # 为什么内核里必须有这个工具
--
-- `agent.spawn` 早就算得出"用哪条命令起一个干净的 agent"，但**没有任何工具调它**，
-- 于是主对话想把一段调查派出去，只能自己一口气做完 —— 全部历史都压在同一个上下文
-- 里。这是"自由"缺的最后一块硬功能：能派活，才能并行、才能把脏活关在别人的窗口里。
--
-- # 为什么用文件收它的输出，而不是读管道
--
-- 宿主自己写着（host/proc/mod.rs:112）：回调在 Lua 阻塞期间不会触发。所以子进程的
-- 输出必须落到**文件**上，我们再读文件 —— 和 `mcp.client` 解决同一件事的办法一样。
-- 顺带的好处：那个日志就是"它到底跑了什么"的证据，会话重启也不丢。
--
-- # 为什么立刻返回
--
-- 子任务要跑几分钟。如果 `delegate` 等到它结束，主对话就被堵住了 —— 那和自己做完
-- 没有区别，只是多了一层进程。派出去、立刻回来、需要时再取，这才是派活。

local M = {}

-- 等第一帧的时间。实测 v2 从启动到 `session.start` 约 60ms，这里留一个数量级的余量。
-- 700ms 不够：装了包（--packs all）时启动要 1~2 秒，于是明明起来了还返回"还没看到 session.start"。
local FIRST_FRAME_MS = 3000

local function trim(text) return (tostring(text or ""):gsub("^%s+", ""):gsub("%s+$", "")) end

local function module(name)
  local found = package.loaded[name]
  if type(found) == "table" then return found end
  local ok, loaded = pcall(require, name)
  return ok and type(loaded) == "table" and loaded or nil
end

local function log_dir()
  local home = host.home or "."
  local dir = home .. "/delegate"
  host.fs.mkdirp(dir)
  return dir
end

-- 子代理日志是子进程 stdout/stderr 的重定向文件，没有任何东西替它截断：每派一次就
-- 多一个（.log/.task/.json），跑久了 delegate/ 会一直涨。只留最近 120 个，起子代理
-- 之前清一遍（次数少，代价小）。导出成 M.prune_logs 只为能单独验它。
local LOG_KEEP = 120
local function prune_logs(keep)
  keep = tonumber(keep) or LOG_KEEP
  local dir = log_dir()
  local entries = host.fs.list(dir) or {}
  if #entries <= keep then return 0 end
  table.sort(entries, function(a, b) return (a.mtime or 0) > (b.mtime or 0) end)
  local removed = 0
  for index = keep + 1, #entries do
    if not entries[index].is_dir then
      if host.fs.remove(dir .. "/" .. entries[index].name) then removed = removed + 1 end
    end
  end
  return removed
end


-- 命令行 → 一行 shell 命令。带空格的参数一律加引号：prompt 里几乎必然有空格。
--
-- Windows 走的是 `cmd /c`，它的引号规则**不是** POSIX：`\"` 在 cmd 里不是转义，
-- 多词任务会被拆成好几个参数（实测子代理日志里 error: unrecognized subcommand 'with'），
-- 带换行的整条命令还会被 cmd 判成语法错误（日志都不生成）。
-- 所以内层引号按 cmd 的写法写成两个 `""`。
local function quote(word)
  local text = tostring(word)
  if host.os == "windows" then
    if not text:find('[%s"&|<>^()%%]') then return text end
    return '"' .. text:gsub('"', '""') .. '"'
  end
  if not text:find('[%s"]') then return text end
  return '"' .. text:gsub('"', '\\"') .. '"'
end

local function command_of(spec)
  local parts = { quote(spec.exe) }
  for _, one in ipairs(spec.args or {}) do parts[#parts + 1] = quote(one) end
  return table.concat(parts, " ")
end

-- 起一个子进程，把 stdout/stderr 都倒进一个日志文件。返回 pid 和日志路径。
local function launch(spec, cwd, log, taskfile)
  local line = command_of(spec)
  -- 任务从 stdin 喂进去：命令行里没有它，就不存在引号/换行被 shell 拆坏的问题
  -- （两端 shell 的重定向写法一样）。
  if taskfile then line = line .. " < " .. quote(taskfile) end
  line = line .. " > " .. quote(log) .. " 2>&1"
  local pid, err
  if host.os == "windows" then
    -- 走 cmd：宿主没有"重定向到文件"的能力，而 shell 有。
    pid, err = host.proc.spawn { exe = "cmd", args = { "/c", line }, cwd = cwd, env = spec.env }
  else
    pid, err = host.proc.spawn { exe = "sh", args = { "-c", line }, cwd = cwd, env = spec.env }
  end
  if type(pid) == "table" then pid = pid.pid end
  if type(pid) ~= "number" then return nil, tostring(err or "起不来") end
  return pid
end

-- 从日志里认出一个事件行。
local function events_of(text)
  local out = {}
  for line in (text or ""):gmatch("[^\n]+") do
    local trimmed = line:match("^%s*(.-)%s*$")
    if trimmed:sub(1, 1) == "{" then
      local ok, decoded = pcall(host.json_decode, trimmed)
      if ok and type(decoded) == "table" and type(decoded.ev) == "string" then
        out[#out + 1] = decoded
      end
    end
  end
  return out
end

-- 忙等一小会儿，等第一帧出现。最多二十几轮，比引入定时器简单。
local function await_session(log)
  local deadline = (host.now and host.now() or os.time() * 1000) + FIRST_FRAME_MS
  while true do
    local body = host.fs.read(log)
    if type(body) == "string" then
      for _, event in ipairs(events_of(body)) do
        if event.ev == "session.start" and type(event.session) == "string" then
          return event.session
        end
      end
      -- 实际落盘的是**一整坨 pretty-print 的 JSON**（不是逐行事件），里面写的是
      -- `session_id`。以前只按"每行一个事件"扫，于是永远认不出会话 id，
      -- 那条"还没看到 session.start"的分支永远走 —— `delegate_check{session=…}`
      -- 也就一直是死的。这里补两条：整份解析 + 兜底的正则。
      local ok, whole = pcall(host.json_decode, body)
      if ok and type(whole) == "table" then
        local said = whole.session_id or whole.session
        if type(said) == "string" and said ~= "" then return said end
      end
      local found = body:match('"session_id"%s*:%s*"([^"%s]+)"')
      if found then return found end
      found = body:match('"session"%s*:%s*"([^"%s]+)"')
      if found then return found end
    end
    if (host.now and host.now() or os.time() * 1000) >= deadline then return nil end
    if type(host.sleep) == "function" then host.sleep(30) end
  end
end

--- 派一个子任务出去。立刻返回，不等它跑完。
---
--- 参数 `{ task, cwd, packs, model, session }`：model 是**这次子代理用哪个模型**
--- （不给就跟全局设置一样；走 CLI 的 --model，不动 settings.json）。
---   * `task`   整段任务（它看不到这段对话，所以必须自带全部背景）
---   * `cwd`    它在哪里跑（默认继承当前目录）
---   * `packs`  它看得见哪些包（`"none"` / `"all"` / 逗号分隔；默认 none）
---   * `session` 续在已有会话上（不给就是新会话）
function M.delegate(args)
  args = type(args) == "table" and args or {}
  local task = trim(args.task)
  if task == "" then return "要给 task：它看不到这段对话，任务必须自己说完整。" end

  local spawn = module("agent.spawn")
  if not spawn or type(spawn.spawn) ~= "function" then
    return "内核里没有 agent.spawn，派不了子任务"
  end

  -- 用哪份内核起子代理：**默认用当前这份正在跑的 exe**。
  --
  -- 以前是 delegate_cli 优先。结果 settings 里指到一份旧 exe 时，
  -- 那份旧 exe 不认 `-p -`（从 stdin 读任务），把 "-" 当成了提示词 ——
  -- 子代理收到一个减号，回你"你想做什么"。所以默认改成自己这份。
  -- delegate_cli 只在"认不出自己 exe"时才兜底（换内核的入口还在）。
  local store = package.loaded["settings"]
  local cli = nil
  if type(store) == "table" and type(store.read) == "function" then
    local ok, value = pcall(store.read, "delegate_cli")
    if ok and type(value) == "string" and value ~= "" then cli = value end
  end

  -- 先按"自己这份 exe"算（exe 不给 → agent.spawn 按当前进程找自己的 exe）。
  -- 用 pcall 包住：`agent.spawn` 找不到 exe 时是 **抛错** 不是返回 nil，
  -- 不包的话兜底那段根本走不到（实测错误直接穿透成"工具 delegate 抛错"）。
  local sub_model = trim(args.model) ~= "" and trim(args.model) or nil
  local good, spec, err = pcall(spawn.spawn, {
    prompt = task,
    cwd = trim(args.cwd) ~= "" and trim(args.cwd) or nil,
    packs = args.packs,
    model = sub_model,
    bare = false,
  })
  if not good then
    spec, err = nil, spec
  end
  if not spec and cli ~= nil then
    -- 自己这份认不出来时，才用设置里的 delegate_cli 兜底。
    local ok2, made, why = pcall(spawn.spawn, {
      prompt = task,
      cwd = trim(args.cwd) ~= "" and trim(args.cwd) or nil,
      packs = args.packs,
      model = sub_model,
      bare = false,
      exe = cli,
    })
    if ok2 then
      spec, err = made, why
    else
      spec, err = nil, made
    end
  end
  if not spec then return ("算不出启动命令：%s"):format(tostring(err)) end

  -- 续跑同一段对话时把 `--new-session` 换成 `--session <id>`
  local session = trim(args.session)
  if session ~= "" then
    local fixed = {}
    for _, one in ipairs(spec.args or {}) do
      if one ~= "--new-session" then fixed[#fixed + 1] = one end
    end
    fixed[#fixed + 1] = "--session"
    fixed[#fixed + 1] = session
    spec.args = fixed
  end

  -- 把 `-p <任务>` 从命令行摘掉：任务正文写文件，由 stdin 喂进去。
  -- （原来它直接进 cmd 的命令行 —— 多词、引号、换行都会被拆坏。）
  local kept, task_text = {}, nil
  local given = spec.args or {}
  local index = 1
  while index <= #given do
    if given[index] == "-p" then
      -- `-p -` = "从 stdin 读"（cli.main: prompt == "-" 那条路）。
      -- 不能整个摘掉 -p：没有 -p 又没命令时，内核会去**开窗口**
      -- （实测日志里只有 "[ui] 端口 8765 被占用"）。
      if given[index + 1] ~= nil then task_text = given[index + 1] end
      kept[#kept + 1] = "-p"
      kept[#kept + 1] = "-"
      index = index + 2
    else
      kept[#kept + 1] = given[index]
      index = index + 1
    end
  end
  spec.args = kept

  pcall(prune_logs)


  local stamp = tostring(os.time()) .. "-" .. tostring(math.random(1000, 9999))
  local log = log_dir() .. "/" .. (session ~= "" and session or "new") .. "-" .. stamp .. ".log"

  local taskfile = log_dir() .. "/" .. stamp .. ".task"
  -- 空白子代理默认会先寒暄一句（"Hi! What would you like to work on?"）——
  -- 它带完整人格，只有 `--bare --packs none` 时才有引导语。所以开场白由这里给：
  -- 你就是这次派来的子代理，只做这一件事，不要寒暄、不要反问。
  local body = "你是被派来执行下面这一件事的子代理：只做这件事，做完用一段话回答。"
    .. "不要寒暄、不要问我需要什么。\n\n" .. (task_text or task)
  host.fs.write(taskfile, body)

  local pid = launch(spec, spec.cwd or trim(args.cwd) ~= "" and trim(args.cwd) or nil, log, taskfile)
  if not pid then return ("起不来：%s"):format(tostring(err)) end

  local id = await_session(log)
  -- 日志名里那个 session 是"要续的名字"（新会话时就是 "new"），而调用方手上拿到的
  -- 是**派生出来的 id**。没有这张指针，delegate_check{session=…} 会找不到日志 ——
  -- 而"我给了会话 id 却查不到进度"是最容易让人以为子任务死了的那种错。
  if id then
    host.fs.write(log_dir() .. "/" .. id .. ".json",
      (host.json_encode({ log = log, pid = pid, session = id }) or "{}") .. "\n")
  end
  local lines = {
    ("已派出（pid %d）"):format(pid),
    ("日志：%s"):format(log),
  }
  if id then
    lines[#lines + 1] = ("会话：%s"):format(id)
  else
    -- 第一帧没等到不代表失败：可能是包装载慢。如实说，别假装知道 id。
    lines[#lines + 1] = "还没看到 session.start（可能还在装载包），先用日志看它在干什么"
  end
  lines[#lines + 1] = "用 delegate_check 读进度，或者直接把日志路径交给 read/bash。"
  return table.concat(lines, "\n")
end

--- 读一个子任务的进度。参数 `{ log, session, tail }`。
function M.delegate_check(args)
  args = type(args) == "table" and args or {}
  local log = trim(args.log)
  if log == "" then
    local session = trim(args.session)
    if session == "" then return "要给 log（delegate 返回的那个日志路径），或者给 session。" end
    local dir = log_dir()
    -- 先看指针文件：那是 delegate 自己写下的"这个会话的日志在哪"。
    local pointer = host.fs.read(dir .. "/" .. session .. ".json")
    if type(pointer) == "string" then
      local ok, decoded = pcall(host.json_decode, pointer)
      if ok and type(decoded) == "table" and type(decoded.log) == "string" then
        log = decoded.log
      end
    end
    -- 没有指针（比如老日志），再按文件名找。
    if log == "" then
    local entries = host.fs.list(dir)
    local best, best_mtime = nil, -1
    for _, entry in ipairs(type(entries) == "table" and entries or {}) do
      if not entry.is_dir and entry.name:find(session, 1, true) and (entry.mtime or 0) > best_mtime then
        best, best_mtime = entry.name, entry.mtime or 0
      end
    end
    if not best then return ("delegate 目录里没有会话 %s 的日志"):format(session) end
    log = dir .. "/" .. best
    end
  end

  local body = host.fs.read(log)
  if type(body) ~= "string" then return ("读不了 %s"):format(log) end
  local events = events_of(body)
  if #events == 0 then return ("%s 里还没有事件（可能刚起来）"):format(log) end

  local done, failure, texts, tools, session = false, nil, {}, 0, nil
  for _, event in ipairs(events) do
    if event.ev == "session.start" then session = event.session end
    if event.ev == "text" and type(event.delta) == "string" then texts[#texts + 1] = event.delta end
    if event.ev == "tool.start" then tools = tools + 1 end
    if event.ev == "session.end" or event.ev == "turn.end" then done = true end
    if event.ev == "error" then failure = tostring(event.message or "错误") end
  end

  local tail = tonumber(args.tail) or 1200
  local answer = table.concat(texts)
  if #answer > tail then answer = "…" .. answer:sub(-tail) end

  local lines = {
    ("进度：%s"):format(done and "已结束" or "还在跑"),
    ("会话：%s"):format(tostring(session or args.session or "?")),
    ("工具调用：%d 次，事件 %d 条"):format(tools, #events),
  }
  if failure then lines[#lines + 1] = ("失败：%s"):format(failure) end
  if answer ~= "" then
    lines[#lines + 1] = "它说的话（末尾）："
    lines[#lines + 1] = answer
  end
  return table.concat(lines, "\n")
end

M.prune_logs = prune_logs
return M