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

-- 三家都认的 MCP 协议版本。协商在 initialize 里做（见 M.start），这里只是
-- "客户端先说哪一版"的默认值。
local PROTOCOL_VERSION = "2024-11-05"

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

-- 写中继脚本。对所有服务器都一样，但放在各自的目录里，
-- 免得两个服务器同时启动时抢同一个文件。
--
-- 以前这里还写一个 wait.sh（起一个 bash+tail 去"等下一行"）。删掉它的原因很具体：
-- Windows 上起一个子进程要 1~2 秒，而超时是按秒算的 —— 2 秒的超时实测拖到 4.6 秒，
-- 报出来的"超时"比真实超时还慢，而且每次等待都留一个可能被漏杀的 tail。等一行这件
-- 事改成在 Lua 里轮询 out 文件（见 receive），既不花进程，也能按毫秒收口。
local function write_scripts(dir)
  local relay = dir .. "/relay.sh"
  local wrote, err = host.fs.write(relay, table.concat({
    "in=$1; out=$2; err=$3; shift 3",
    -- exec：pid 不变，所以 host.proc.kill(pid) 杀的就是服务器本身，而不是壳。
    -- --pid=$$ 让 tail 在服务器死后自己走，不会剩一个进程攥着 in 文件。
    'exec "$@" >"$out" 2>"$err" < <(tail -n +1 -f ' .. TAIL .. ' --pid=$$ "$in")',
  }, "\n") .. "\n")
  if not wrote then return nil, ("mcp: 写不了中继脚本 %s：%s"):format(relay, tostring(err)) end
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

-- 读一个文件的所有完整行，认不出 UTF-8 的字节不报错（lossy）。
--
-- 为什么必须有这条路：严格读（read_lines）在**任意一行**不是合法 UTF-8 时直接失败，
-- 而这件事一定会发生 —— 中文 Windows 上 python 打的 stderr 是 cp936，不少服务器
-- 还会把带中文的日志/通知写到 stdout。严格读一失败，游标就永远不前进，于是那条
-- 之后的**每个**请求都超时（实测：一行 cp936 通知让之后 4 个请求全挂）。
--
-- 只取尾部：被读的多半是日志，而 read_lines 每次都从第 1 行数起 —— 11 MB / 4 万行
-- 实测 242 毫秒一次，25 毫秒一轮轮询就是每秒 40 次全量扫盘。read_tail 是 seek 到
-- 末尾的 36 毫秒读 4 MB，且 lossy：它从中间切进来最多劈坏一行，那一行本来也不是
-- 我们要的（见 pump）。
local LOSSY_CAP = 1 * 1024 * 1024

local function lossy_lines(path, cap)
  local text = host.fs.read_tail(path, cap or LOSSY_CAP)
  if type(text) ~= "string" then return nil end
  local out, at, length = {}, 1, #text
  while at <= length do
    local stop = text:find("\n", at, true)
    if not stop then break end -- 结尾没有换行的那截是"还没写完"，不是行
    out[#out + 1] = (text:sub(at, stop - 1):gsub("\r$", ""))
    at = stop + 1
  end
  return out
end

-- 尾巴里从哪一条开始是"上次读完之后才来的"。
--
-- read_tail 没有行号，所以靠一条**内容锚点**对齐：上次记住最后读进来的那一行，
-- 这次在尾巴里从后往前找它，找到就从它后面接着数。锚点找不到（尾巴被切更短了、
-- 或者服务器把文件截了）就当整段尾巴都是新的 —— 宁可重收一遍，也不能漏掉一条回应，
-- 漏的代价是那个请求白等满一个超时。
--
-- 先试小窗口（128 KB，几十微秒）再放大：绝大多数时候一条新回应就落在这个窗口里，
-- 每 25 毫秒读 1 MB 是白烧的 I/O。窗口里找不到锚点才说明"新来的比这一整个窗口还长"
-- 或"文件被截短了"，那才值得读大窗口。
local SMALL_TAIL = 128 * 1024

local function fresh_tail(server)
  local anchor = server.anchor
  local loose, from
  for _, cap in ipairs { SMALL_TAIL, LOSSY_CAP } do
    loose = lossy_lines(server.out_path, cap)
    if loose then
      from = 0
      if anchor ~= nil and #anchor > 0 then
        for index = #loose, 1, -1 do
          if loose[index] == anchor then from = index break end
        end
      end
      -- 找到了（或还没有锚点，说明此前一条都没读过）：这个窗口就够。
      if from > 0 or anchor == nil then break end
    end
  end
  if not loose then return {} end
  local fresh = {}
  for index = from + 1, #loose do fresh[#fresh + 1] = loose[index] end
  if #loose > 0 then server.anchor = loose[#loose] end
  return fresh
end

-- 严格读完再兜底 lossy。严格这一路先走，是为了正常情况（所有行都是 UTF-8）仍然
-- 拿到"按行号精确的游标"，不动大文件的一部分都不读。
--
-- 一旦严格读失败过，这台服务器就**记着**走尾巴（`server.lossy`）：坏行会一直在
-- 文件里（文件只增不减），每次 25 毫秒再从头扫一遍整份文件只为再失败一次，是
-- 每秒几十次的纯浪费 —— 11 MB / 4 万行实测 242 毫秒一次。
local function drain(server)
  if not server.lossy then
    local lines = host.fs.read_lines(server.out_path, server.cursor + 1, 0)
    if lines then
      server.cursor = server.cursor + #lines
      if #lines > 0 then server.anchor = lines[#lines] end
      return lines
    end
    server.lossy = true
  end
  return fresh_tail(server)
end

-- stderr 只留最后几行，而且必须走 lossy：stderr 恰恰是最容易不是 UTF-8 的那一路。
-- 以前这里 read_lines 整份读：既会在第一行 cp936 上失败（于是"服务器死因"变成空白），
-- 又要求每次超时都把整份读完。
local function stderr_tail(server)
  local loose = lossy_lines(server.err_path, 64 * 1024) or {}
  local out = {}
  for index = math.max(1, #loose - 4), #loose do
    out[#out + 1] = loose[index]
  end
  local text = table.concat(out, "\n"):gsub("%s+$", "")
  if text == "" then return "" end
  return "；stderr：" .. text
end

-- 一边等一边收。以前这里每轮都起一个 bash+tail 子进程"等下一行"：
-- Windows 上一个这样的子进程要 1~2 秒才起来，于是 2 秒的超时实测拖到 4.6 秒，
-- 而且每次超时都会留下一个 tail。改成在 Lua 里按小步轮询 out 文件 —— 不花进程，
-- 超时能按毫秒收口，也顺带把"等一行"和"收一行"变成同一件事。
local POLL_MS = 25

-- 收到但不属于当前请求的回应按 id 存起来：并发发出两个请求时，先回来的那条
-- （是别人的）以前会被直接丢掉，那个请求只能等满一个超时。这也是 `take` 要用
-- `inbox` 而不是"扫一眼没我的就扔"的唯一原因。
--
-- 这里**不**用 `host.fs.list` 的 size 做"有没有变"的哨兵：Windows 上目录里那个
-- size 是目录索引的缓存值，对一个正被别的进程写着的文件，实测 4 秒内一直报 0
-- （字节其实早就在里面了）。拿它当哨兵等于永远不再读 → 每个请求都超时。直接数
-- 尾巴里的新行，成本见 fresh_tail（128 KB 窗口）。
local function pump(server)
  local fresh = drain(server)
  if #fresh > 0 then server.last_move = now_ms() end
  for _, line in ipairs(fresh) do
    local ok, message = pcall(host.json_decode, line)
    if ok and type(message) == "table" then
      local id = message.id
      if id ~= nil then
        server.inbox[id] = message
      end
      -- 没有 id 的是服务器的通知（日志、进度、list_changed），本来就不该等。
    else
      -- 一行不是 JSON：服务器往 stdout 打了日志，或者是被 lossy 读坏的一行。
      -- 以前这里当场把请求判成"不是 JSON"失败；不这样做的理由和证据是同一个：
      -- 用户的服务器会打日志，而一条日志不该废掉一个工具调用。留在计数里给
      -- 报错文案用（见 skipped 的说明），但不挡道。
      server.skipped = (server.skipped or 0) + 1
    end
  end
  return #fresh
end

local function error_text(error)
  if type(error) == "table" then
    return ("%s%s"):format(tostring(error.message or "无消息"),
      error.code and (" (code %s)"):format(tostring(error.code)) or "")
  end
  return tostring(error)
end

-- 服务器退出时说什么。握手还没做完就退出，和"跑起来之后挂了"是两件事：
-- 前者多半是命令没找到 / cwd 不存在 / 参数写错（bash 的 relay 打一句
-- `exec: X: not found` 就走了），用户看到"已退出"不知道去改哪；后者是运行时崩了。
local function failed(server)
  local text = ("mcp: 服务器 %s 已退出（pid %d）%s"):format(server.id, server.pid, stderr_tail(server))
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

local function receive(server, id, method, timeout)
  local deadline = now_ms() + timeout * 1000
  -- 一次请求从哪个时刻开始算"这段时间有没有动静"。和 last_move 比大小就知道
  -- 是"服务器在动只是这件事慢"还是"它整个卡住了"（见下面的 verdict）。
  server.mark = now_ms()
  while true do
    local found, result, err = take(server, id)
    if found then return result, err end
    if not host.proc.alive(server.pid) then
      -- 进程已经走了：最后再收一次 out，避免"回应和退出同一瞬间"被当成超时。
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
          .. "（stderr 在 %s）"):format(server.pid, tostring(timeout), server.err_path)
      else
        verdict = ("进程还活着并且在往外写（这段时间它写了别的输出），所以这是**慢**"
          .. "而不是挂了：这件事本来就要超过 %s 秒"):format(tostring(timeout))
      end
      return nil, ("mcp: %s 超时：%s 秒内没回 %s%s%s；%s"):format(
        server.id, tostring(timeout), method, extra, tail, verdict)
    end
    -- 小步睡：25 毫秒是"一条回应多出来的延迟"的上限，再小只是白烧 CPU。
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
    cursor = 0,
    seq = 0,
    -- 收到的回应按请求 id 存，见 pump。
    inbox = {},
    -- 最后读进来的那一行（读尾巴时对齐用），见 fresh_tail。
    anchor = nil,
    timeout = spec.timeout,
  }
  -- in 必须是空文件：tail -n +1 -f 从一个不存在的文件开始跟，后面的写入看不见。
  for _, path in ipairs { server.in_path, server.out_path, server.err_path } do
    local cleared, clear_err = host.fs.write(path, "")
    if not cleared then return nil, ("mcp: 清不了 %s：%s"):format(path, tostring(clear_err)) end
  end

  local args = { dir .. "/relay.sh", server.in_path, server.out_path, server.err_path, spec.command }
  for _, value in ipairs(args_of(spec)) do args[#args + 1] = value end
  -- 起不来要说人话：命令不存在、cwd 不存在、没有权限，这三种的修法完全不同，
  -- 而 spawn 只在错里给一句 "starting X: program not found"。把命令和 cwd 都带上，
  -- 再补一句该查什么 —— 用户看到的第一句话就是能动手的那句话。
  local pid, spawn_err = host.proc.spawn {
    exe = server.shell,
    args = args,
    cwd = spec.cwd,
    env = env_pairs(spec.env),
  }
  if not pid then
    local where = type(spec.cwd) == "string" and spec.cwd ~= ""
      and ("（cwd=%s）"):format(spec.cwd) or ""
    return nil, ("mcp: 起不了 %s：命令 %q%s 没能启动：%s。"
      .. "常见原因：命令不在 PATH 上、路径写错、或 cwd 不存在"):format(
      id, tostring(spec.command), where, tostring(spawn_err))
  end
  server.pid = pid
  server.command = spec.command
  server.cwd = spec.cwd
  SERVERS[id] = server

  -- 协议版本：三家都认的 2024-11-05 是默认；调用方要指定就给 spec.protocol_version。
  -- 不写死成一个常量字符串，是因为团队里手写的小服务器常常只认某一个版本，而换版本
  -- 该是一行配置而不是改代码。
  local asked = type(spec.protocol_version) == "string" and spec.protocol_version ~= ""
    and spec.protocol_version or PROTOCOL_VERSION

  -- 版本取三家都认的那个；调用方要指定就给 spec.protocol_version。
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
  server.protocol = (type(answered) == "string" and answered ~= "") and answered or asked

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

-- 留下目录里的 out / err：服务器退出后要看它最后说了什么，就靠这两个文件。
--
-- 顺序要紧：先杀再摘登记。以前反过来 —— 杀失败时登记已经没了，于是一次"杀不掉"
-- 之后再也停不掉那台服务器（`stop` 回"没有这个服务器"），进程和它的 tail 一直留着。
-- 杀成功的判断还必须看返回值：`host.proc.kill` 的契约是 `true | nil, err`，而
-- 已经死掉的进程也算成功（调用方要的就是"它不在跑"）。
function M.stop(id)
  local server = SERVERS[id]
  if not server then
    return nil, ("mcp.stop: 没有 %s 这个服务器"):format(tostring(id))
  end
  -- tree：中继的 tail 是子进程，只杀服务器会留下它攥着 out / in 文件。
  local killed, kill_err = host.proc.kill(server.pid, true)
  if not killed then
    return nil, ("mcp: 杀不掉 %s（pid %d）：%s"):format(id, server.pid, tostring(kill_err))
  end
  SERVERS[id] = nil
  return true
end

--- 停掉所有服务器。给一次性 CLI 退出前用。
---
--- 不起这一步的后果很具体：中继的 tail / bash 会继续跑，并且继承着控制台句柄，
--- 于是 `ngu -p` 打完了答案却"不退出"——调用方看到的是命令挂住。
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
