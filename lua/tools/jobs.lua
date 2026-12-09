-- 后台作业：一个进程 + 一份日志，登记信息在 <home>/jobs/<id>.meta。
--
-- 退出码不靠宿主：spawn 拿到 pid 就返回、不留子进程句柄，进程没了再 wait 只会报
-- "open pid: error 87"。所以由包在外面的壳把 $? 写进 <id>.exit。

local M = {}

local DEFAULT_TAIL = 200

-- "$0" 是壳自己，"$1" 是命令脚本；路径用参数传，省掉给命令和日志路径加引号。
local RUNNER = '"$0" "$1" > "$2" 2>&1; echo $? > "$3"'

local function jobs_dir()
  local home = host.home
  if type(home) ~= "string" or home == "" then
    error("jobs: 没有 home 目录，宿主没给 host.home", 3)
  end
  return home .. "/jobs"
end

local function path_of(id, ext)
  return jobs_dir() .. "/" .. id .. "." .. ext
end

-- 用哪层壳要和 bash 工具一致；本文件不许 require 它，只能自己认一遍。不退回 PATH
-- 上的 bash：Windows 那个是 WSL，文件系统和 cwd 都不通。
local function shell()
  local custom = os.getenv("NGU_SHELL")
  if type(custom) == "string" and custom ~= "" then
    return custom:match("^(%S+)")
  end
  if host.os ~= "windows" then
    return "sh"
  end
  for _, path in ipairs { "C:/Program Files/Git/bin/bash.exe", "C:/Program Files/Git/usr/bin/bash.exe" } do
    if host.fs.exists(path) then return path end
  end
  error("jobs: 找不到 Git Bash，设 NGU_SHELL 指向一个 POSIX 壳", 3)
end

local function ordinal(id)
  return tonumber(id:match("(%d+)$")) or 0
end

-- 重启后要接着排：撞上同名就是覆盖别人的日志，而 write 是覆盖。
local function next_id()
  local top = 0
  for _, entry in ipairs(host.fs.list(jobs_dir()) or {}) do
    local n = ordinal(entry.name:match("^(job%-%d+)%.") or "")
    if n > top then top = n end
  end
  return "job-" .. (top + 1)
end

local function read_meta(id)
  if type(id) ~= "string" or id == "" or id:find("[/\\]") then
    error("jobs: 作业 id 不是一个裸名字", 3)
  end
  local text = host.fs.read(path_of(id, "meta"))
  if not text then return nil end
  local field = {}
  for part in (text .. "\0"):gmatch("([^%z]*)%z") do
    field[#field + 1] = part
  end
  return { id = id, command = field[1], cwd = field[2], pid = tonumber(field[3]) }
end

-- 退出码落盘了就一定跑完了；没落盘才去问进程。
local function exit_code(id)
  return tonumber((host.fs.read(path_of(id, "exit")) or ""):match("%-?%d+"))
end

function M.start(opts)
  if type(opts) ~= "table" then
    error("jobs.start: 参数必须是一张表 { command, cwd }", 2)
  end
  local command, cwd = opts.command, opts.cwd
  if type(command) ~= "string" or command == "" then
    error("jobs.start: 需要 command（要跑的那条命令行）", 2)
  end
  if cwd ~= nil and (type(cwd) ~= "string" or cwd == "") then error("jobs.start: cwd 要么不给，要么是非空字符串", 2) end

  local exe = shell()
  local made, mkdir_err = host.fs.mkdirp(jobs_dir())
  if not made then
    return nil, ("jobs.start: 建不了作业目录：%s"):format(tostring(mkdir_err))
  end
  local id = next_id()
  local script = path_of(id, "sh")
  local wrote, write_err = host.fs.write(script, command .. "\n")
  if not wrote then
    return nil, ("jobs.start: 写不了 %s：%s"):format(script, tostring(write_err))
  end

  local spawned, spawn_err = host.proc.spawn {
    exe = exe, cwd = cwd,
    args = { "-c", RUNNER, exe, script, path_of(id, "log"), path_of(id, "exit") },
  }
  -- 契约说回 { pid }，宿主现在直接回数字。
  local pid = type(spawned) == "table" and spawned.pid or spawned
  if type(pid) ~= "number" then
    host.fs.remove(script)
    return nil, ("jobs.start: %s 起不来：%s"):format(exe, tostring(spawn_err))
  end
  local kept, meta_err = host.fs.write(path_of(id, "meta"), table.concat({ command, cwd or "", tostring(pid) }, "\0"))
  if not kept then
    host.proc.kill(pid, true)
    host.fs.remove(script)
    return nil, ("jobs.start: 写不了登记文件：%s"):format(tostring(meta_err))
  end
  return { id = id }
end

function M.list()
  local dir = jobs_dir()
  local entries = host.fs.list(dir)
  if not entries then
    if not host.fs.exists(dir) then return {} end
    return nil, ("jobs.list: 读不了 %s"):format(dir)
  end

  local jobs = {}
  for _, entry in ipairs(entries) do
    local id = not entry.is_dir and entry.name:match("^(job%-%d+)%.meta$")
    local meta = id and read_meta(id)
    if meta then
      local code = exit_code(id)
      jobs[#jobs + 1] = {
        id = id,
        command = meta.command,
        running = code == nil and type(meta.pid) == "number" and host.proc.alive(meta.pid),
        exit = code,
      }
    end
  end
  table.sort(jobs, function(a, b) return ordinal(a.id) < ordinal(b.id) end)
  return jobs
end

function M.output(id, tail)
  local meta = read_meta(id)
  if not meta then
    return nil, ("jobs.output: 没有 %s 这个作业"):format(tostring(id))
  end
  -- 日志还没建出来是"作业刚起、一个字没说"，不是读失败。
  local log = path_of(id, "log")
  if not host.fs.exists(log) then return { text = "" } end
  local lines, read_err = host.fs.read_lines(log, 1, 0)
  if not lines then
    return nil, ("jobs.output: 读不了 %s：%s"):format(log, tostring(read_err))
  end
  -- tail 是"最后多少行"而不是字节：一行一条输出，人和模型都按行数说。
  local keep = math.tointeger(tail)
  if not keep or keep <= 0 then keep = DEFAULT_TAIL end
  local kept = {}
  for index = math.max(1, #lines - keep + 1), #lines do
    kept[#kept + 1] = lines[index]
  end
  return { text = table.concat(kept, "\n") }
end

function M.kill(id)
  local meta = read_meta(id)
  if not meta then
    return nil, ("jobs.kill: 没有 %s 这个作业"):format(tostring(id))
  end
  -- 没有退出码又已经不在：pid 可能被系统转给了别人，不能再按它对号入座。
  if exit_code(id) ~= nil or type(meta.pid) ~= "number" or not host.proc.alive(meta.pid) then
    return true
  end
  local killed, kill_err = host.proc.kill(meta.pid, true)
  -- 宿主 kill 成功回的是 nil（契约写 true），只有第二个返回值是字符串才算失败。
  if not killed and type(kill_err) == "string" then
    return nil, ("jobs.kill: 停不掉 pid %s：%s"):format(tostring(meta.pid), kill_err)
  end
  return true
end

return M
