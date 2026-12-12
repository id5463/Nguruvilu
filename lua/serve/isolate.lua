-- 隔离调度：每个对话在自己的进程里跑一轮。
--
-- # 为什么
--
-- 进程内跑回合意味着所有对话共用一个 Lua 状态：设置、包集合、技能、工具表、
-- 压缩缓存全是同一份。于是"这个对话只用这几个包"只能靠过滤，而一个包的坏代码
-- 能把所有对话一起拖死。
--
-- 这里改成：父进程只做 HTTP 和排队，**每一轮派一个干净的子进程**去跑，子进程的
-- JSON 事件由父进程原样转发到总线（`/api/poll` 那边看到的东西不变）。
--
-- # 失败怎么办
--
-- 任何一步算不出启动命令、或子进程起不来，都返回 `nil, reason`，调用方回退到
-- 进程内跑 —— "隔离没做到"比"这条消息没了"轻得多。

local M = {}

local function need(name)
  return package.loaded[name] or require(name)
end

--- 派一轮并转发它的事件。返回 `true` 表示这一轮由子进程跑完了。
---
--- `body` 是 `/api/prompt` 放进队列的那份 JSON（`{text, session, packs}`）。
function M.run_turn(flags, body, wait_ms)
  local spawn = need("agent.spawn")
  if type(spawn) ~= "table" or type(spawn.spawn) ~= "function" then
    return nil, "没有 agent.spawn"
  end

  local ok, spec = pcall(spawn.spawn, {
    prompt = body.text,
    packs = body.packs,
    -- 裸启动会跳过所有包：隔离的意义就是"这一轮只装它该装的"，
    -- 具体装哪些由下面的会话覆盖文件决定。
    bare = false,
  })
  if not ok or type(spec) ~= "table" then return nil, "算不出启动命令" end

  -- 续在指定会话上：把 `--new-session` 换成 `--session <id>`
  local session = body.session
  if type(session) == "string" and session ~= "" then
    local args = {}
    for _, one in ipairs(spec.args or {}) do
      if one ~= "--new-session" then args[#args + 1] = one end
    end
    args[#args + 1] = "--session"
    args[#args + 1] = session
    spec.args = args
  end

  local spawned, pid = pcall(host.proc.spawn, {
    exe = spec.exe,
    args = spec.args,
    cwd = spec.cwd,
    env = spec.env,
  })
  if not spawned then return nil, ("起不来：%s"):format(tostring(pid)) end
  local child = type(pid) == "table" and pid.pid or pid
  if type(child) ~= "number" then return nil, "拿不到子进程 pid" end

  -- 转发：子进程的每一行 JSON 就是一条事件，父进程原样 emit 进总线。
  local function flush()
    -- 名字是 take_output：取走即清空，stdout / stderr 分开给
    local got = host.proc.take_output(child)
    local lines = type(got) == "table" and got.stdout or nil
    if type(lines) ~= "table" then return 0 end
    local count = 0
    for _, line in ipairs(lines) do
      if type(line) == "string" and line ~= "" then
        host.emit(line)
        count = count + 1
      end
    end
    return count
  end

  local deadline = os.time() + math.floor((wait_ms or 600000) / 1000)
  while host.proc.alive(child) and os.time() < deadline do
    if host.cancelled() then
      pcall(host.proc.kill, child, true)
      break
    end
    flush()
    host.sleep(50)
  end

  -- 收尾：进程退出后缓冲区里可能还有最后几行，漏掉它们等于丢 turn.end
  flush()
  return true
end

return M
