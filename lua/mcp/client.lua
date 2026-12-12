-- MCP stdio 客户端：JSON-RPC，一行一条。
--
-- 为什么中间垫一层 bash：host.proc.spawn 的 Lua 绑定把 on_stdout / on_stderr 写死
-- 成 None（host/proc/mod.rs），Lua 既拿不到子进程管道的字节，也没有往 stdin 写的
-- 口子。于是用三个文件当中继：一个喂 stdin，两个接 stdout / stderr。

local M = {}

-- 读一个设置；没有 settings 模块就用调用方给的默认值。
local function setting(key, fallback)
  local store = package.loaded["settings"]
  if type(store) == "table" and type(store.read) == "function" then
    local ok, value = pcall(store.read, key)
    if ok and value ~= nil then return value end
  end
  return fallback
end

local DEFAULT_TIMEOUT = 60

-- tail -f 的轮询间隔：一条请求多出来的延迟就是这个量级，再小只是白烧 CPU。
local TAIL = "-s 0.02"

local SERVERS = {}

local GIT_BASH = {
  "C:/Program Files/Git/bin/bash.exe",
  "C:/Program Files/Git/usr/bin/bash.exe",
}

-- 中继壳要的是 POSIX 的进程替换，cmd 没有。不退回 PATH 上的 bash：Windows 那个是
-- WSL，文件系统和 cwd 都不通。
local function shell()
  if host.os ~= "windows" then return "sh" end
  for _, path in ipairs(GIT_BASH) do
    if host.fs.exists(path) then return path end
  end
  error("mcp: Windows 上找不到 Git Bash，起不了 stdio 服务器的中继壳", 3)
end

local function base()
  return (host.home:gsub("\\", "/")) .. "/mcp"
end

-- 契约里 host.proc.spawn 的 env 是 {key, value} 有序对，MCP 的配置习惯是字典；
-- 两种都收，转成宿主认的那一种。
local function env_pairs(env)
  if type(env) ~= "table" then return nil end
  local out = {}
  for key, value in pairs(env) do
    if type(key) == "number" then
      out[#out + 1] = { tostring(value[1]), tostring(value[2]) }
    else
      out[#out + 1] = { tostring(key), tostring(value) }
    end
  end
  return out
end

local function args_of(spec)
  local args = {}
  for _, value in ipairs(spec.args or {}) do
    args[#args + 1] = tostring(value)
  end
  return args
end

-- 宿主的 host.now 还没装。退回 os.time 只有秒精度，但等超时这件事由
-- host.proc.wait 在操作系统里计时，这个数只用来算"还能再等多久"。
local function now_ms()
  if type(host.now) == "function" then return host.now() end
  return os.time() * 1000
end

-- 写中继和等待脚本。两者对所有服务器都一样，但放在各自的目录里，
-- 免得两个服务器同时启动时抢同一个文件。
local function write_scripts(dir)
  local relay = dir .. "/relay.sh"
  local wrote, err = host.fs.write(relay, table.concat({
    "in=$1; out=$2; err=$3; shift 3",
    -- exec：pid 不变，所以 host.proc.kill(pid) 杀的就是服务器本身，而不是壳。
    -- --pid=$$ 让 tail 在服务器死后自己走，不会剩一个进程攥着 in 文件。
    'exec "$@" >"$out" 2>"$err" < <(tail -n +1 -f ' .. TAIL .. ' --pid=$$ "$in")',
  }, "\n") .. "\n")
  if not wrote then return nil, ("mcp: 写不了中继脚本 %s：%s"):format(relay, tostring(err)) end

  -- 等一行用的：从 cursor 之后开始跟，来一行就退；服务器死了 tail 也退，
  -- 于是等待不会永远挂着。
  local wait = dir .. "/wait.sh"
  wrote, err = host.fs.write(wait, table.concat({
    'out=$1; from=$2; pid=$3',
    'exec tail -n +$(( from + 1 )) -f ' .. TAIL .. ' --pid="$pid" "$out" | head -n 1 > /dev/null',
  }, "\n") .. "\n")
  if not wrote then return nil, ("mcp: 写不了等待脚本 %s：%s"):format(wait, tostring(err)) end
  return true
end

local function send(server, message)
  local line, err = host.json_encode(message)
  if not line then
    return nil, ("mcp: 编码 %s 失败：%s"):format(tostring(message.method), tostring(err))
  end
  local wrote, write_err = host.fs.append(server.in_path, line .. "\n")
  if not wrote then
    return nil, ("mcp: 写不了 %s 的 stdin：%s"):format(server.id, tostring(write_err))
  end
  return true
end

-- 只取完整的行：read_lines 会丢掉没有换行结尾的尾巴，正好是"服务器还没写完"。
local function drain(server)
  local lines = host.fs.read_lines(server.out_path, server.cursor + 1, 0)
  if not lines then return {} end
  server.cursor = server.cursor + #lines
  return lines
end

local function stderr_tail(server)
  local lines = host.fs.read_lines(server.err_path, 1, 0) or {}
  local out = {}
  for index = math.max(1, #lines - 4), #lines do
    out[#out + 1] = lines[index]
  end
  local text = table.concat(out, "\n"):gsub("%s+$", "")
  if text == "" then return "" end
  return "；stderr：" .. text
end

-- 挡住直到 out 多一行、或者服务器死、或者到点。不在这里忙等：空转会把一个核烧满，
-- 而 host.proc.wait 的等待是操作系统的事。
local function await_line(server, seconds)
  local pid, err = host.proc.spawn {
    exe = server.shell,
    args = { server.wait_path, server.out_path, tostring(server.cursor), tostring(server.pid) },
  }
  if not pid then return nil, ("mcp: 起不了等待进程：%s"):format(tostring(err)) end
  -- wait 的 timeout 是整秒的 u64，给小数会被宿主拒掉。
  local code = host.proc.wait(pid, math.max(1, math.ceil(seconds)))
  if code == nil then
    host.proc.kill(pid, true)
    return false
  end
  return true
end

local function error_text(error)
  if type(error) == "table" then
    return ("%s%s"):format(tostring(error.message or "无消息"),
      error.code and (" (code %s)"):format(tostring(error.code)) or "")
  end
  return tostring(error)
end

local function failed(server)
  return ("mcp: 服务器 %s 已退出（pid %d）%s"):format(server.id, server.pid, stderr_tail(server))
end

-- 已经到的行里找自己那条回应。没有 id 的是服务器的通知，id 对不上的是别处残留
-- 的回应，都丢掉继续等。
local function take(server, id)
  for _, line in ipairs(drain(server)) do
    local message, decode_err = host.json_decode(line)
    if not message then
      return true, nil, ("mcp: %s 的 stdout 不是 JSON（%s）：%s"):format(
        server.id, tostring(decode_err), line)
    end
    if message.id == id then
      if message.error ~= nil then return true, nil, error_text(message.error) end
      return true, message.result
    end
  end
  return false
end

local function receive(server, id, method, timeout)
  local deadline = now_ms() + timeout * 1000
  while true do
    local found, result, err = take(server, id)
    if found then return result, err end

    local remaining = (deadline - now_ms()) / 1000
    if remaining <= 0 then
      return nil, ("mcp: %s 在 %s 秒内没回 %s%s"):format(
        server.id, timeout, method, stderr_tail(server))
    end
    local woke, wait_err = await_line(server, remaining)
    if woke == nil then return nil, wait_err end

    found, result, err = take(server, id)
    if found then return result, err end
    -- 等待进程退了两件事都可能：来了别的行（上面已经收走），或者服务器死了——
    -- tail --pid 看到进程没了就退。
    if not host.proc.alive(server.pid) then return nil, failed(server) end
  end
end

function M.request(opts)
  if type(opts) ~= "table" then
    error("mcp.request: 参数必须是一张表 {id, method, params, timeout}", 2)
  end
  local server = SERVERS[opts.id]
  if not server then
    return nil, ("mcp.request: 没有 %s 这个服务器，先 mcp.start"):format(tostring(opts.id))
  end
  if type(opts.method) ~= "string" or opts.method == "" then
    error("mcp.request: 需要 method", 2)
  end
  -- 设置里的 mcp_timeout_secs 优先于常量：MCP 服务器慢起来是几分钟级的，
  -- 60 秒的写死值让"偶发慢"变成"每次都要怀疑配置"。
  local fallback = tonumber(setting("mcp_timeout_secs", DEFAULT_TIMEOUT)) or DEFAULT_TIMEOUT
  local timeout = opts.timeout or server.timeout or fallback

  server.seq = server.seq + 1
  local id = server.seq
  local sent, send_err = send(server, {
    jsonrpc = "2.0",
    id = id,
    method = opts.method,
    params = opts.params or {},
  })
  if not sent then return nil, send_err end
  return receive(server, id, opts.method, timeout)
end

function M.start(spec)
  if type(spec) ~= "table" then
    error("mcp.start: 参数必须是一张表 {id, command, args, env, cwd}", 2)
  end
  local id = spec.id
  if type(id) ~= "string" or id == "" or id:find("[/\\%s]") then
    error("mcp.start: id 要是不带路径分隔符和空白的非空字符串", 2)
  end
  if type(spec.command) ~= "string" or spec.command == "" then
    error("mcp.start: 需要 command（要起的那个可执行文件）", 2)
  end
  -- 同一个 id 起两次会悄悄把第一个的管道文件清空，坏在别处比坏在这里更难查。
  if SERVERS[id] then
    error(("mcp.start: %s 已经在跑（pid %d），先 mcp.stop"):format(id, SERVERS[id].pid), 2)
  end

  local dir = base() .. "/" .. id
  local made, mk_err = host.fs.mkdirp(dir)
  if not made then return nil, ("mcp: 建不了 %s：%s"):format(dir, tostring(mk_err)) end
  local ok, script_err = write_scripts(dir)
  if not ok then return nil, script_err end

  local server = {
    id = id,
    dir = dir,
    shell = shell(),
    in_path = dir .. "/in",
    out_path = dir .. "/out",
    err_path = dir .. "/err",
    wait_path = dir .. "/wait.sh",
    cursor = 0,
    seq = 0,
    timeout = spec.timeout,
  }
  -- in 必须是空文件：tail -n +1 -f 从一个不存在的文件开始跟，后面的写入看不见。
  for _, path in ipairs { server.in_path, server.out_path, server.err_path } do
    local cleared, clear_err = host.fs.write(path, "")
    if not cleared then return nil, ("mcp: 清不了 %s：%s"):format(path, tostring(clear_err)) end
  end

  local args = { dir .. "/relay.sh", server.in_path, server.out_path, server.err_path, spec.command }
  for _, value in ipairs(args_of(spec)) do args[#args + 1] = value end
  local pid, spawn_err = host.proc.spawn {
    exe = server.shell,
    args = args,
    cwd = spec.cwd,
    env = env_pairs(spec.env),
  }
  if not pid then
    return nil, ("mcp: 起不了 %s（%s）：%s"):format(id, spec.command, tostring(spawn_err))
  end
  server.pid = pid
  SERVERS[id] = server

  local result, init_err = M.request {
    id = id,
    method = "initialize",
    params = {
      protocolVersion = spec.protocol_version or "2024-11-05",
      capabilities = {},
      clientInfo = { name = "nguruvilu", version = "0.1.0" },
    },
  }
  if result == nil then
    M.stop(id)
    return nil, ("mcp: %s 的 initialize 失败：%s"):format(id, tostring(init_err))
  end
  -- 握手在客户端说"我准备好了"之后才算完。
  local notified, notify_err = send(server, { jsonrpc = "2.0", method = "notifications/initialized" })
  if not notified then
    M.stop(id)
    return nil, notify_err
  end
  return { id = id, pid = pid, server = result }
end

--- 这台服务器是不是已经在跑。
---
--- 装载器每个回合都会重新建工具表（`cli.main`），而"服务器"的生命周期是进程级的，
--- 两者不是一个节奏。没有这个查询，第二回合就会拿同一个 id 再 `start` 一次，
--- 撞上"已经在跑"，那看起来像装载失败，其实什么都没坏。
function M.running(id)
  return SERVERS[id] ~= nil
end

-- 留下目录里的 out / err：服务器退出后要看它最后说了什么，就靠这两个文件。
function M.stop(id)  local server = SERVERS[id]
  if not server then
    return nil, ("mcp.stop: 没有 %s 这个服务器"):format(tostring(id))
  end
  SERVERS[id] = nil
  -- tree：中继的 tail 和还在等的 wait.sh 是子进程，只杀服务器会留下它们。
  local killed, kill_err = host.proc.kill(server.pid, true)
  if not killed then
    return nil, ("mcp: 杀不掉 %s（pid %d）：%s"):format(id, server.pid, tostring(kill_err))
  end
  return true
end

--- 停掉所有服务器。给一次性 CLI 退出前用。
---
--- 不起这一步的后果很具体：中继的 tail / bash 会继续跑，并且继承着控制台句柄，
--- 于是 `ngu -p` 打完了答案却"不退出"——调用方看到的是命令挂住。
function M.stop_all()
  local stopped = {}
  for id in pairs(SERVERS) do
    local ok = pcall(M.stop, id)
    if ok then stopped[#stopped + 1] = id end
  end
  table.sort(stopped)
  return stopped
end

return M
