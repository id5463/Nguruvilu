-- MCP stdio 客户端：JSON-RPC，一行一条。
--
-- 传输就是宿主给的两根管道：`host.proc.spawn` 起进程、`host.proc.write_stdin` 写
-- 一行、`host.proc.take_output` 把子进程写出来的行取回来。没有中间文件，没有
-- bash 中继，没有 tail -f。
--
-- # 为什么不再垫一层 bash + 文件 + tail -f
--
-- 上一版是三个文件当中继（一个喂 stdin，两个接 stdout / stderr，靠 bash 的进程
-- 替换 + `tail -f -s 0.02` 把 in 文件的变化喂给服务器的 stdin）。那层东西三笔账：
--
--   1. **延迟**：一条请求的"写进去"变成了"往文件 append 一行，等 tail 发现"。
--      本机实测 60 条请求：`tail -f` 那条腿 25~622 ms（一次 1161 ms），中位 29 ms；
--      同一台机器上走管道 1~6 ms，40 条请求中位 2 ms。总延迟的 95% 以上都在
--      `tail` 那条腿上，而且它在 HDD 上随磁盘一忙就抖。
--   2. **进程**：一台服务器多一个 bash + 一个 tail。`tail --pid=$$` 才勉强跟着退；
--      漏杀就是攥着控制台句柄的僵尸（`ngu -p` 打完了不退出，旧账里就是这么来的）。
--   3. **复杂度**：文件既没有行号也没有"读到哪了"，于是得自己在 Lua 里补：128 KB
--      / 1 MB 两级尾巴、内容锚点对齐、UTF-8 严格读失败后退回 lossy…… 这些宿主
--      `proc/pump` 已经做了：`read_until(b'\n')` 拼半行（写一半的 JSON 天然拼回），
--      `proc/decode.rs` 按"UTF-8 → 系统 ANSI 代码页 → lossy"解码（cp936 的中文
--      日志不再是代替符）。
--
-- # 为什么还留一个 bash 启动器（只在直接 spawn 失败时用）
--
-- `host.proc.spawn` 的 exe 走 Rust 的 `Command::new`，Windows 上不认 PATHEXT：
-- `npx` 这种只有 `npx.cmd` 垫片的命令直接 spawn 是 "program not found"（实测）。
-- 所以直接 spawn 起不来时退回 `bash -c 'exec "$@"' _ <命令> <参数…>`：bash 负责
-- 按 PATH 找 .cmd，`exec` 之后 stdin / stdout 仍然是宿主那两根管道（不经文件、
-- 没有 tail）。实测这条退路起 `npx --version` 出 11.6.1，起 python 和直接 spawn
-- 一样快（spawn 11~16 ms）。Unix 上退回 `sh -c 'exec "$@"' _`，同理。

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

-- 三家都认的 MCP 协议版本。协商在 initialize 里做（见 M.start），这里只是
-- "客户端先说哪一版"的默认值。
local PROTOCOL_VERSION = "2024-11-05"

local SERVERS = {}

local GIT_BASH = {
  "C:/Program Files/Git/bin/bash.exe",
  "C:/Program Files/Git/usr/bin/bash.exe",
}

-- 直接 spawn 起不来时用的启动壳（见文件头）。找不到 Git Bash 也还能直接 spawn，
-- 所以这里不抛错，回 nil 让调用方决定怎么报。
--
-- 不退回 PATH 上的 bash：Windows 那个是 WSL，文件系统和 cwd 都不通。
local function shell()
  if host.os ~= "windows" then return "sh" end
  for _, path in ipairs(GIT_BASH) do
    if host.fs.exists(path) then return path end
  end
  return nil
end

local function base()
  return (host.home:gsub("\\", "/")) .. "/mcp"
end

-- 契约里 host.proc.spawn 的 env 是 {key, value} 有序对，MCP 的配置习惯是字典；
-- 两种都收，转成宿主认的那一种（空值 = 删掉这个变量，见 host/proc/spawn.rs）。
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

local function now_ms()
  if type(host.now) == "function" then return host.now() end
  return os.time() * 1000
end

-- 轮询的一跳。管道版一次 `take_output` 只要 ~0.01 ms（200 次实测 2 ms），而
-- `host.sleep` 的粒度大约是"要的 + 1.5 ms"（sleep(1) 实测 2.5 ms）：所以 2 ms
-- 一跳的往返是 4 ms 量级，每秒 500 次轮询只花 CPU 的百分之几。以前文件版给
-- 25 ms 是因为每次轮询要 read_tail 一百 KB（几十微秒到几毫秒），现在那个成本
-- 没有了，延迟也就不必再付。
local POLL_MS = 2

-- stderr 只留最后几行在内存里（报错文案用），整份留到服务器死了再落一次盘。
--
-- 以前 stderr 每次轮询都从文件读一遍（read_tail 64 KB）。接管管道之后有个新
-- 风险：`take_output` 一取就把宿主那里的缓冲清空 —— 不自己留一份，服务器死了
-- 它说过什么就真没了（"为什么起不来"的原始报错就在 stderr 里）。
-- 但也不能每行写盘：append 一行 2.9 ms（200 次实测 571 ms），那是热路径。
-- 所以攒在内存里（上限 ERR_KEEP：一个刷日志刷屏的服务器不会把内存吃光），
-- 死亡/停止时写一次文件。
--
-- 文件里是**留下来的那 2000 行**，不是完整日志 —— 文案里不许把它说成完整日志。
local ERR_KEEP = 2000

local function note_stderr(server, line)
  local log = server.err_log
  log[#log + 1] = line
  if #log > ERR_KEEP then table.remove(log, 1) end
end

local function flush_stderr(server)
  if #server.err_log == 0 or server.err_flushed then return end
  server.err_flushed = true
  host.fs.write(server.err_path, table.concat(server.err_log, "\n") .. "\n")
end

-- stderr 的最后几行，接在一句人话后面。
local function stderr_tail(server)
  local log = server.err_log
  if #log == 0 then return "" end
  local out = {}
  for index = math.max(1, #log - 4), #log do
    out[#out + 1] = log[index]
  end
  local text = table.concat(out, "\n"):gsub("%s+$", "")
  if text == "" then return "" end
  return ("；stderr：%s"):format(text)
end

-- 收到但不属于当前请求的回应按 id 存起来：并发发出两个请求时，先回来的那条
-- （是别人的）以前会被直接丢掉，那个请求只能等满一个超时。
--
-- 这里**不**用 `host.fs.list` 的 size 当"有没有变"的哨兵：Windows 上目录索引那个
-- size 是缓存值，对着一个正被别的进程写的文件实测一直落后一整轮（4 秒内报 0，
-- 而文件里早就有字节了）。现在管道版根本不需要哨兵 —— `take_output` 取走即给答案。
local function pump(server)
  local got = host.proc.take_output(server.pid)
  local moved = 0
  if type(got) == "table" then
    for _, line in ipairs(type(got.stdout) == "table" and got.stdout or {}) do
      moved = moved + 1
      if type(line) == "string" and line ~= "" then
        local ok, message = pcall(host.json_decode, line)
        if ok and type(message) == "table" then
          if message.id ~= nil then server.inbox[message.id] = message end
          -- 没有 id 的是服务器的通知（日志、进度、list_changed），本来就不该等。
        else
          -- 一行不是 JSON：服务器往 stdout 打了日志。一条日志不该废掉一个工具
          -- 调用，所以只记数（报错文案里说"另有 N 行不是 JSON"），不挡道。
          server.skipped = (server.skipped or 0) + 1
          server.noise = tostring(line)
        end
      end
    end
    for _, line in ipairs(type(got.stderr) == "table" and got.stderr or {}) do
      if type(line) == "string" then note_stderr(server, line) end
    end
  end
  if moved > 0 then server.last_move = now_ms() end
  return moved
end

local function send(server, message)
  local line, err = host.json_encode(message)
  if not line then
    return nil, ("mcp: 编码 %s 失败：%s"):format(tostring(message.method), tostring(err))
  end
  -- `host.proc.write_stdin` 一定会补一个换行（见 host/proc/spawn.rs 的 write_line），
  -- 所以一条消息必须一次写完、里面不能有裸换行：JSON 编码把字符串里的换行转义成
  -- \n 两个字，正好满足。
  --
  -- 写之前先把已经回来的输出取走：Windows 的管道容量是 64 KB（实测 63 KB 不堵、
  -- 64 KB 堵住），我们的 stdout 管满了子进程就堵在写 stdout 上，这时我们再往
  -- stdin 写，两边互相等着。先排空一次把这条死锁拆掉。
  --
  -- 剩下一处没法在 Lua 里绕开：**载荷本身大于管容量、而服务器正忙（没在读 stdin）**
  -- 时，这一句 write_stdin 会阻塞到服务器来读为止 —— 实测把 100 KB 写给一个正在
  -- 干活 6 秒的 python 堵了 6.3 秒，也就是"超时 60 秒"在这条路上会变成 60+60 秒。
  -- 不能像文件版那样整条消息慢慢来（write_stdin 每调一次就多一个换行，切段会变成
  -- 几条非法 JSON-RPC 行）。真遇到的话：调小那次调用的参数，或者把大载荷改走包
  -- 自己的工具（`read` 读文件）。普通的调用参数是几百字节到几 KB，离 64 KB 很远。
  pump(server)
  local wrote, write_err = host.proc.write_stdin(server.pid, line)
  if not wrote then
    local alive = host.proc.alive(server.pid)
    return nil, ("mcp: 写不进 %s 的 stdin：%s%s"):format(server.id, tostring(write_err),
      alive and "" or ("（进程已经不在了：" .. tostring(server.command) .. "）"))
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

-- 服务器退出时说什么。握手还没做完就退出，和"跑起来之后挂了"是两件事：
-- 前者多半是命令没找到 / cwd 不存在 / 参数写错，用户看到"已退出"不知道去改哪。
local function failed(server)
  flush_stderr(server)
  local text = ("mcp: 服务器 %s 已退出（pid %d）%s"):format(server.id, server.pid, stderr_tail(server))
  if #server.err_log > 0 then
    -- 不说"整份"：文件里是保留下来的最后 2000 行（见 ERR_KEEP），超出的老行丢了。
    text = text .. ("（stderr 留了一份在 %s）"):format(server.err_path)
  end
  if not server.ready then
    text = text .. ("\n——它在握手（initialize）阶段就退：这段阶段能出的事只有三样："
      .. "命令 %q 起不来（不在 PATH 上 / 要给绝对路径）、cwd 不存在、参数写错。"
      .. "stderr 里通常是它自己的原话。"):format(tostring(server.command))
  end
  return text
end

-- 自己那条回应到了没。到的都进 inbox，自己的取走；别人的留着给那一位来取。
local function take(server, id)
  pump(server)
  local message = server.inbox[id]
  if message == nil then return false end
  server.inbox[id] = nil
  if message.error ~= nil then return true, nil, error_text(message.error) end
  return true, message.result
end

-- 进程刚走的时候，管道里往往还剩最后一行（pump 线程读到 EOF 才收工，比进程
-- 退出晚一瞬间）。所以死亡之后不是立刻判失败，而是再收一小会儿，直到连续两
-- 次取空。实测 200 次"进程一死就取"的窗口里丢掉的行是 0 行，这一圈是保险。
local AFTER_DEATH_MS = 150

local function settle(server)
  local deadline = now_ms() + AFTER_DEATH_MS
  local quiet = 0
  while now_ms() < deadline and quiet < 2 do
    if pump(server) == 0 then quiet = quiet + 1 else quiet = 0 end
    if quiet < 2 then host.sleep(1) end
  end
end

local function receive(server, id, method, timeout)
  local deadline = now_ms() + timeout * 1000
  -- 一次请求从哪个时刻开始算"这段时间有没有动静"。和 last_move 比大小就知道
  -- 是"服务器在动只是这件事慢"还是"它整个卡住了"（见下面的 verdict）。
  server.mark = now_ms()
  while true do
    local found, result, err = take(server, id)
    if found then return result, err end
    if not host.proc.alive(server.pid) then
      -- 进程已经走了：把管道里最后几行收干净，避免"回应和退出同一瞬间"被当成失败。
      settle(server)
      found, result, err = take(server, id)
      if found then return result, err end
      return nil, failed(server)
    end
    local left = deadline - now_ms()
    if left <= 0 then
      -- 超时文案要让模型一眼分出"这台服务器慢/挂了"和"它还在跑只是这一件事久"：
      --   * 进程还活着 + 这段时间一行都没来 → 它卡在别的活上，或者这件事就是要这么久
      --   * 中间来过别的行（说明它在动） → 是**执行慢**，不是挂了；加时间重试有意义
      -- 这两句话对模型的下一步完全不同（重试 / 换工具 / 去问人），所以判词跟着
      -- "这段时间有没有动静"走，而不是只说一句"没回"。
      local quiet = (server.last_move or 0) <= (server.mark or 0)
      local tail = stderr_tail(server)
      local skipped = server.skipped
      local extra = (skipped and skipped > 0)
        and ("（另有 %d 行 stdout 不是 JSON，已跳过）"):format(skipped) or ""
      local verdict
      if quiet then
        verdict = ("进程还活着（pid %d）但这段时间它一行没写：可能卡在别的活上，"
          .. "或者这一件事就是比 %s 秒更久。别反复重试同一个调用，先看看服务器在干什么"
          .. "（它的 stderr 等它退出/被 stop 时才落到 %s）"):format(
          server.pid, tostring(timeout), server.err_path)
      else
        verdict = ("进程还活着并且在往外写（这段时间它写了别的输出），所以这是**慢**"
          .. "而不是挂了：这件事本来就要超过 %s 秒"):format(tostring(timeout))
      end
      return nil, ("mcp: %s 超时：%s 秒内没回 %s%s%s；%s"):format(
        server.id, tostring(timeout), method, extra, tail, verdict)
    end
    host.sleep(math.min(POLL_MS, math.max(1, math.floor(left))))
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

-- spawn 一台服务器：先直接起，起不来才退回 bash 启动器（理由见文件头）。
local function spawn_server(spec, args)
  local base_spec = { cwd = spec.cwd, env = env_pairs(spec.env) }
  local first, first_err = host.proc.spawn {
    exe = spec.command, args = args, cwd = base_spec.cwd, env = base_spec.env,
  }
  if first then return first, nil, "直接" end
  local sh = shell()
  if not sh then return nil, first_err, nil end
  local wrapped = { "-c", 'exec "$@"', "_", spec.command }
  for _, value in ipairs(args) do wrapped[#wrapped + 1] = value end
  local second, second_err = host.proc.spawn {
    exe = sh, args = wrapped, cwd = base_spec.cwd, env = base_spec.env,
  }
  if second then return second, nil, ("经 " .. sh) end
  -- 两个错都带上：第一个说"这个命令宿主的 spawn 找不到"，第二个说"连 bash 也
  -- 找不到"——后者才真是用户要去改 PATH 的那句话。
  return nil, ("%s；退回 %s 启动器也失败：%s"):format(tostring(first_err), sh,
    tostring(second_err)), nil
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
  -- 同一个 id 起两次会悄悄把第一个的登记盖掉，坏在别处比坏在这里更难查。
  if SERVERS[id] then
    error(("mcp.start: %s 已经在跑（pid %d），先 mcp.stop"):format(id, SERVERS[id].pid), 2)
  end

  local dir = base() .. "/" .. id
  local made, mk_err = host.fs.mkdirp(dir)
  if not made then return nil, ("mcp: 建不了 %s：%s"):format(dir, tostring(mk_err)) end

  local server = {
    id = id,
    dir = dir,
    -- stderr 整份存在这里（见 note_stderr / flush_stderr）。stdout 不落盘：那是
    -- JSON-RPC 的应答，动辄几十 KB，每条都写盘比它本身还慢。
    err_path = dir .. "/err",
    seq = 0,
    -- 收到的回应按请求 id 存，见 pump。
    inbox = {},
    -- stderr 的行（内存里攒着，死了再写盘）。
    err_log = {},
    skipped = 0,
    timeout = spec.timeout,
  }

  local pid, spawn_err, how = spawn_server(spec, args_of(spec))
  if not pid then
    -- 起不来要说人话：命令不存在、cwd 不存在、没有权限，这三种的修法完全不同，
    -- 而 spawn 只在错里给一句 "starting X: program not found"。把命令和 cwd 都带上，
    -- 再补一句该查什么 —— 用户看到的第一句话就是能动手的那句话。
    local where = type(spec.cwd) == "string" and spec.cwd ~= ""
      and ("（cwd=%s）"):format(spec.cwd) or ""
    return nil, ("mcp: 起不了 %s：命令 %q%s 没能启动：%s。"
      .. "常见原因：命令不在 PATH 上、路径写错、或 cwd 不存在"):format(
      id, tostring(spec.command), where, tostring(spawn_err))
  end
  server.pid = pid
  server.command = spec.command
  server.cwd = spec.cwd
  server.how = how
  SERVERS[id] = server

  -- 协议版本：三家都认的 2024-11-05 是默认；调用方要指定就给 spec.protocol_version。
  -- 不写死成一个常量字符串，是因为团队里手写的小服务器常常只认某一个版本，而换版本
  -- 该是一行配置而不是改代码。
  local asked = type(spec.protocol_version) == "string" and spec.protocol_version ~= ""
    and spec.protocol_version or PROTOCOL_VERSION

  local result, init_err = M.request {
    id = id,
    method = "initialize",
    params = {
      protocolVersion = asked,
      capabilities = {},
      clientInfo = { name = "nguruvilu", version = "0.1.0" },
    },
  }
  if result == nil then
    M.stop(id)
    return nil, ("mcp: %s 的 initialize 失败：%s"):format(id, tostring(init_err))
  end
  -- 回的不是对象就不是一次成功的握手（有些服务器在 initialize 直接回一句字符串
  -- 抱怨版本不支持）：这时报原话，不要拿它往下走。
  if type(result) ~= "table" then
    M.stop(id)
    return nil, ("mcp: %s 的 initialize 回了一个 %s 而不是对象：%s"):format(
      id, type(result), tostring(result))
  end
  -- 服务器回的版本记下来，供 tools/list 之类的语义判断用。不回版本的服务器按请求
  -- 时的版本算 —— 不算失败：把一台能用的服务器挡在门外，比版本号少一个字段更糟。
  local answered = result.protocolVersion
  server.protocol = (type(answered) == "string" and answered ~= "")
    and answered or asked

  -- 握手在客户端说"我准备好了"之后才算完：不少服务器在收到这条之前不认 tools/list。
  local notified, notify_err = send(server, { jsonrpc = "2.0", method = "notifications/initialized" })
  if not notified then
    M.stop(id)
    return nil, notify_err
  end
  server.ready = true
  return { id = id, pid = pid, server = result, protocol = server.protocol }
end

--- 这台服务器是不是已经在跑。
---
--- 装载器每个回合都会重新建工具表（`cli.main`），而"服务器"的生命周期是进程级的，
--- 两者不是一个节奏。没有这个查询，第二回合就会拿同一个 id 再 `start` 一次，
--- 撞上"已经在跑"，那看起来像装载失败，其实什么都没坏。
function M.running(id)
  return SERVERS[id] ~= nil
end

-- 停掉一台服务器，把它说过的 stderr 留一份在盘上。
--
-- 顺序要紧：先杀再摘登记。以前反过来 —— 杀失败时登记已经没了，于是一次"杀不掉"
-- 之后再也停不掉那台服务器（`stop` 回"没有这个服务器"），进程和它的 tail 一直
-- 留着。杀成功的判断还必须看返回值：`host.proc.kill` 的契约是 `true | nil, err`，
-- 而已经死掉的进程也算成功（调用方要的就是"它不在跑"）。
function M.stop(id)
  local server = SERVERS[id]
  if not server then
    return nil, ("mcp.stop: 没有 %s 这个服务器"):format(tostring(id))
  end
  -- 死之前把管道里剩的行收干净（顺带落一份 stderr），否则它会散在宿主的内存里。
  pump(server)
  flush_stderr(server)
  -- tree：经 bash 启动器起的服务器，子进程是它的孩子，只杀父进程会留下子进程攥着管道。
  local killed, kill_err = host.proc.kill(server.pid, true)
  if not killed then
    return nil, ("mcp: 杀不掉 %s（pid %d）：%s"):format(id, server.pid, tostring(kill_err))
  end
  SERVERS[id] = nil
  return true
end

--- 停掉所有服务器。给一次性 CLI 退出前用。
---
--- 不起这一步的后果很具体：还活着的服务器继承着控制台句柄，于是 `ngu -p` 打完了
--- 答案却"不退出"——调用方看到的是命令挂住。
---
--- 返回**真的停掉了**的那些 id（不是"调过 stop"的那个）：以前这里只看 pcall 成没成，
--- 而 `stop` 失败是 `nil, 原因` 而不是抛错 —— 于是杀失败的服务器也进了"已停掉"名单，
--- 调用方以为干净了，进程其实还在。
function M.stop_all()
  local stopped, stranded = {}, {}
  local ids = {}
  for id in pairs(SERVERS) do ids[#ids + 1] = id end
  table.sort(ids)
  for _, id in ipairs(ids) do
    local ok, done = pcall(M.stop, id)
    if ok and done then
      stopped[#stopped + 1] = id
    else
      stranded[#stranded + 1] = id
    end
  end
  if #stranded > 0 then
    -- 不抛错（调用方多半是退出路径），但要说出来：stranded 里的 id 是真的还在跑。
    io.stderr:write(("[mcp] 这些服务器没能停掉，进程还在：%s\n"):format(table.concat(stranded, ", ")))
  end
  return stopped
end

--- 这台服务器现在用的协议版本（initialize 里协商出来的那个）。
function M.protocol(id)
  local server = SERVERS[id]
  return server and server.protocol or nil
end

return M
