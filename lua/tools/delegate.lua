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
local FIRST_FRAME_MS = 700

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

-- 命令行 → 一行 shell 命令。带空格的参数一律加引号：prompt 里几乎必然有空格。
local function quote(word)
  local text = tostring(word)
  if not text:find('[%s"]') then return text end
  return '"' .. text:gsub('"', '\\"') .. '"'
end

local function command_of(spec)
  local parts = { quote(spec.exe) }
  for _, one in ipairs(spec.args or {}) do parts[#parts + 1] = quote(one) end
  return table.concat(parts, " ")
end

-- 起一个子进程，把 stdout/stderr 都倒进一个日志文件。返回 pid 和日志路径。
local function launch(spec, cwd, log)
  local line = command_of(spec) .. " > " .. quote(log) .. " 2>&1"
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
    end
    if (host.now and host.now() or os.time() * 1000) >= deadline then return nil end
    if type(host.sleep) == "function" then host.sleep(30) end
  end
end

--- 派一个子任务出去。立刻返回，不等它跑完。
---
--- 参数 `{ task, cwd, packs, model, session }`：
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

  -- 用哪份内核起子代理：设置里的 delegate_cli 优先（它就是"换内核"的入口）。
  local store = package.loaded["settings"]
  local cli = nil
  if type(store) == "table" and type(store.read) == "function" then
    local ok, value = pcall(store.read, "delegate_cli")
    if ok and type(value) == "string" and value ~= "" then cli = value end
  end

  local spec, err = spawn.spawn {
    prompt = task,
    cwd = trim(args.cwd) ~= "" and trim(args.cwd) or nil,
    packs = args.packs,
    bare = false,
    exe = cli,
  }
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

  local stamp = tostring(os.time()) .. "-" .. tostring(math.random(1000, 9999))
  local log = log_dir() .. "/" .. (session ~= "" and session or "new") .. "-" .. stamp .. ".log"

  local pid = launch(spec, spec.cwd or trim(args.cwd) ~= "" and trim(args.cwd) or nil, log)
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

return M
