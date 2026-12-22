-- 后台作业：一个进程 + 一份日志，登记信息在 <home>/jobs/<id>.meta。
--
-- 退出码不靠宿主：spawn 拿到 pid 就返回、不留子进程句柄，进程没了再 wait 只会报
-- "open pid: error 87"。所以由包在外面的壳把 $? 写进 <id>.exit。
--
-- # 元数据（<id>.meta，NUL 分隔的 6 段，老文件只有前 3 段也认）
--   command, cwd, pid, notify("1"/"0"), session(owner), started_at
--
-- notify=1 且结算（.exit 落盘）的作业由内核自动回传：
--   · 回合内：agent.loop 在模型收尾前调 M.consume({session=…}) → 追加合成用户消息继续下一步
--   · 回合外：cli.main 的 serve 循环调 M.take({}) → POST /api/prompt 唤醒对应会话新一轮
-- 消费即 ack（写 <id>.notified），不会回传两次。

local M = {}

local text_util = require("text")

local DEFAULT_TAIL = 200

-- # 为什么**落盘侧不掩码**（.sh / .meta / .log 一律原样写）
--
-- 作业的 `.sh`（`job.start` 写的命令脚本）和 `.meta` 里第 1 段（command）是**要真的
-- 拿去执行的**：把 `API_KEY=sk-…` 改成 `sk-FAK…7890`，子代理/后台命令就拿到一把
-- 无效的 key，作业当场跑不起来 —— 掩码是为了不泄露，不是为了把活弄坏。
--
-- `.log` 是子进程自己 stdout/stderr 的重定向（`RUNNER` 里的 `> "$2"`），Lua 这边
-- 根本没有机会"写之前掩"：内容由被跑的那个进程决定。
--
-- 所以掩码只在**读口**做（jobs.output / jobs.take / jobread.readable 与
-- summary / delegate_check / Rust 的 /api/log 与 /api/agents* 全走同一套规则），
-- 盘上那份原件留着（它是排障证据）。剩下的风险：home 目录本身被同步/备份出去，
-- 那属于文件权限与 home 位置的边界（见 README 的 home 一节），不在这一层的职责里。
--
-- 掩码函数只有一份：`tools.jobread.redact`（懒取：本文件不 require 兄弟模块的
-- 顶层，和取 jobread 的另外两处一样）。
local function redact_of(text)
  if type(text) ~= "string" or text == "" then return text end
  local jr = package.loaded["tools.jobread"]
  if type(jr) ~= "table" then
    local ok, loaded = pcall(require, "tools.jobread")
    jr = ok and type(loaded) == "table" and loaded or nil
  end
  if jr and type(jr.redact) == "function" then
    local ok, masked = pcall(jr.redact, text)
    if ok and type(masked) == "string" then return masked end
  end
  return text
end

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
  for _, path in ipairs { "C:/Program Files/Git/bin/bash.exe", "C:/Program Files/Git/usr/bin/bash.exe", "C:/Program Files/Git/usr/bin/sh.exe" } do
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
  local started = tonumber(field[6]) or 0
  if field[6] == nil then started = 0 end
  return {
    id = id,
    command = field[1] or "",
    cwd = field[2] or "",
    pid = tonumber(field[3]),
    notify = field[4] == "1",
    session = field[5] or "",
    started_at = started,
    -- 第 7 段（新加）：给人/模型看的短标签，比如 delegate 的"子代理「cleanup」"。
    -- 老 meta 只有 6 段，读出来是 nil → ""。
    label = field[7] or "",
  }
end

-- 退出码落盘了就一定跑完了；没落盘才去问进程。
local function exit_code(id)
  if type(id) ~= "string" or id == "" or id:find("[/\\]") then return nil end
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
  if opts.env ~= nil and type(opts.env) ~= "table" then error("jobs.start: env 要么不给，要么是 {key,value} 的列表", 2) end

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
    env = opts.env,
  }
  -- 契约说回 { pid }，宿主现在直接回数字。
  local pid = type(spawned) == "table" and spawned.pid or spawned
  if type(pid) ~= "number" then
    host.fs.remove(script)
    return nil, ("jobs.start: %s 起不来：%s"):format(exe, tostring(spawn_err))
  end
  local me = { command, cwd or "", tostring(pid), opts.notify == true and "1" or "0",
    type(opts.session) == "string" and opts.session or "", tostring(os.time()),
    type(opts.label) == "string" and opts.label or "" }
  local kept, meta_err = host.fs.write(path_of(id, "meta"), table.concat(me, "\0"))
  if not kept then
    host.proc.kill(pid, true)
    host.fs.remove(script)
    return nil, ("jobs.start: 写不了登记文件：%s"):format(tostring(meta_err))
  end
  return { id = id }
end

--- 一个作业的登记信息（没有就是 nil）。
function M.meta_of(id)
  local ok, meta = pcall(read_meta, id)
  return ok and meta or nil
end

--- 一个作业的退出码（还没结算就是 nil）。
function M.exit_of(id)
  return exit_code(id)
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
        -- 命令串只给界面 / job_list 显示（clip 到 90 字），**不拿去执行** —— 所以掩码
        -- 安全：.sh / .meta 里那份原件留着自己跑（见文件头那段"落盘侧不掩码"）。
        command = redact_of(meta.command),
        running = code == nil and type(meta.pid) == "number" and host.proc.alive(meta.pid),
        exit = code,
        notify = meta.notify,
        session = meta.session,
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
  -- tail 是"最后多少行"而不是字节：一行一条输出，人和模型都按行数说。
  local keep = math.tointeger(tail)
  if not keep or keep <= 0 then keep = DEFAULT_TAIL end
  -- 只读尾部：后台作业的日志能到 60MB（子代理的 --json 事件流），整份 read_lines
  -- 每次 job_output / 结算回传都要扫几十 MB。512KB 尾段足够取最后 keep 行。
  if type(host.fs.read_tail) == "function" then
    local raw, err = host.fs.read_tail(log, 512 * 1024)
    if type(raw) ~= "string" then
      return nil, ("jobs.output: 读不了 %s：%s"):format(log, tostring(err))
    end
    local lines = {}
    for line in raw:gmatch("[^\r\n]+") do lines[#lines + 1] = line end
    local kept = {}
    for index = math.max(1, #lines - keep + 1), #lines do
      kept[#kept + 1] = lines[index]
    end
    -- 读口掩码：日志里的 `API_KEY=sk-…` / `Authorization: Bearer …` 抹成首尾各 4 字。
    -- job_output 的 text 直接回给模型，模型会把它写进回答/摘要（真值就顺着转出去了）。
    return { text = redact_of(table.concat(kept, "\n")) }
  end
  local lines, read_err = host.fs.read_lines(log, 1, 0)
  if not lines then
    return nil, ("jobs.output: 读不了 %s：%s"):format(log, tostring(read_err))
  end
  local kept = {}
  for index = math.max(1, #lines - keep + 1), #lines do
    kept[#kept + 1] = lines[index]
  end
  return { text = redact_of(table.concat(kept, "\n")) }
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

--- wait 预算上限（毫秒）：`settings.job_wait_secs`，和 mcp_timeout_secs / plugin_timeout_secs
--- 同一族——都是"这一类等待最多肯花多久"。没配（或 ≤0）就是没有上限。
---
--- 为什么不把它当默认值：`job_output` 的工具说明向模型承诺"wait_ms 默认 0=不等"，
--- 悄悄改成默认等 30 秒会让"看一眼有没有输出"变成"每个 job_output 卡半分钟"
--- （模型常常是轮询式地读）。所以默认仍然是 0，只是把**请求的**等待压到设置的上限。
function M.wait_cap_ms()
  local store = package.loaded["settings"]
  if type(store) ~= "table" then
    local ok, loaded = pcall(require, "settings")
    store = ok and type(loaded) == "table" and loaded or nil
  end
  if not store or type(store.read) ~= "function" then return nil end
  local ok, secs = pcall(store.read, "job_wait_secs")
  secs = ok and tonumber(secs) or nil
  if not secs or secs <= 0 then return nil end
  return math.floor(secs * 1000)
end

--- 等一个作业结算，最多 wait_ms 毫秒。返回退出码；超时返回 nil。
function M.wait(id, wait_ms)
  local budget = math.max(0, math.floor(tonumber(wait_ms) or 0))
  local cap = M.wait_cap_ms()
  if cap and budget > cap then budget = cap end
  local clock = function() return host.now and host.now() or os.time() * 1000 end
  local deadline = clock() + budget
  -- 退避而不是固定 50ms 轮询：每圈要读 .exit、问 pid 活没活，量到一圈 ~3ms；固定 50ms
  -- 在 1 秒预算里要转 30 圈、3 秒 82 圈（实测 fs_reads），而这些读都在忙等一个不会
  -- 提前来的答案。20ms 起步、翻倍到 250ms 封顶：短作业也能毫秒级被发现，长等待则
  -- 一秒钟只问 4 次。每次睡眠不超过剩余预算，超时不会大幅过冲。
  local pause = 20
  local meta = nil
  while true do
    local code = exit_code(id)
    if code ~= nil then return code end
    -- 停止按钮：30 秒预算的等待不该让人按了停止还等到点（host.cancelled 是宿主
    -- 那块原子内存的读端；cli.main 把它接成 agent.loop 的 cancel）。
    if type(host.cancelled) == "function" and host.cancelled() then return nil end
    -- 等一个不存在的作业/已经死掉的进程是没有意义的：以前这里只认 .exit，于是
    -- job_output { id = "job-999", wait_ms = 60000 } 会老老实实阻塞满 60 秒再报
    -- "没有这个作业"。没有 .meta 就直接返回 nil；.exit 没落盘但 pid 已经不在了，
    -- 也不会再落盘了（壳被杀/机器重启），同样立刻返回，让调用方去看日志。
    -- meta 只读一次：一个作业的 pid 在它活着的这段时间里不会变。
    if meta == nil then
      meta = M.meta_of(id) or false
      if meta == false then return nil end
    end
    if type(meta.pid) ~= "number" or not host.proc.alive(meta.pid) then
      -- 再读一次 exit：进程刚结算的瞬间 .exit 可能已写好而 alive 已为 false。
      local late = exit_code(id)
      if late ~= nil then return late end
      return nil
    end
    local left = deadline - clock()
    if left <= 0 then return nil end
    if type(host.sleep) ~= "function" then break end
    host.sleep(math.min(pause, left))
    pause = math.min(pause * 2, 250)
  end
end

--- 已结算、notify=1、还没回传过的作业（按 id 顺序）。opts.session 给了就只挑 owner 是它的。
function M.pending(opts)
  opts = type(opts) == "table" and opts or {}
  local out = {}
  for _, entry in ipairs(host.fs.list(jobs_dir()) or {}) do
    local id = not entry.is_dir and entry.name:match("^(job%-%d+)%.meta$")
    if id then
      local meta = read_meta(id)
      if meta and meta.notify and exit_code(id) ~= nil and not host.fs.exists(path_of(id, "notified")) then
        if opts.session == nil or opts.session == "" or meta.session == opts.session then
          out[#out + 1] = {
            id = id, exit = exit_code(id), command = redact_of(meta.command),
            session = meta.session, log = path_of(id, "log"), label = meta.label,
          }
        end
      end
    end
  end
  table.sort(out, function(a, b) return ordinal(a.id) < ordinal(b.id) end)
  return out
end

--- 把已结算的 notify 作业按 owner 会话分组打包，并 ack（写 .notified）。
--- 返回 { { session = "<owner 或 ''>", text = "【后台作业完成】…" }, … }。
function M.take(opts)
  opts = type(opts) == "table" and opts or {}
  local jobread = package.loaded["tools.jobread"]
  if type(jobread) ~= "table" then
    local ok, mod = pcall(require, "tools.jobread")
    jobread = ok and type(mod) == "table" and mod or nil
  end
  local groups, order = {}, {}
  for _, job in ipairs(M.pending(opts)) do
    local key = opts.session ~= nil and opts.session or (job.session or "")
    local g = groups[key]
    if not g then g = { ids = {}, lines = {} }; groups[key] = g; order[#order + 1] = key end
    local body = ""
    -- 子代理的日志是事件流（每行 {"ev":…}）：渲染成可读的正文/工具，而不是把最后 40 行
    -- 原始 JSON 增量糊到回传消息里（以前回传的就是 40 条 {"delta":…}）。
    if jobread and type(jobread.readable) == "function" then
      local okr, text = pcall(jobread.readable, job.log, { chars = job.label ~= "" and 1600 or 1200 })
      if okr and type(text) == "string" then body = text end
    end
    if body == "" then
      local okb, out = pcall(M.output, job.id, 40)
      if okb and type(out) == "table" then body = tostring(out.text or "") end
    end
    if #body > 1600 then body = "…" .. text_util.tail(body, 1600) end
    g.ids[#g.ids + 1] = job.id
    if type(job.label) == "string" and job.label ~= "" then
      g.lines[#g.lines + 1] = ("[%s完成，退出码 %s，job=%s]"):format(job.label, tostring(job.exit), job.id)
    else
      g.lines[#g.lines + 1] = ("[后台作业 %s 完成，退出码 %s] %s"):format(job.id, tostring(job.exit), redact_of(tostring(job.command or "")))
    end
    if body ~= "" then g.lines[#g.lines + 1] = "输出（末尾）：\n" .. body end
  end
  local wakes = {}
  for _, key in ipairs(order) do
    local g = groups[key]
    for _, id in ipairs(g.ids) do
      pcall(host.fs.write, path_of(id, "notified"), tostring(os.time()))
    end
    -- 出口再抹一遍（幂等）：`g.lines` 里除了 jobread 给的 body，还有 command / label
    -- 这些来自 `.meta` 的字段 —— 这是最后一道，谁来都得过。
    wakes[#wakes + 1] = { session = key, text = redact_of(table.concat(g.lines, "\n")) }
  end
  return wakes
end

--- take 的字符串版：给 agent.loop 用（追加合成用户消息）。没有就是 nil。
function M.consume(opts)
  local wakes = M.take(opts)
  local texts = {}
  for _, one in ipairs(wakes) do texts[#texts + 1] = one.text end
  if #texts == 0 then return nil end
  return table.concat(texts, "\n\n")
end

return M
