-- 包自带 MCP stdio 桥（assembly.yaml 的 lua 装配步骤加载）。
-- 不使用内核 mcp.client / mcp.tools：直接用宿主原生 host.proc.spawn / write_stdin / take_output
-- 拉起并复用 Python MCP 子进程，自己完成 MCP JSON-RPC 握手与 tools/call，再把工具注册进
-- 内核工具表（tools.registry）。工具名与内核 mcp.tools 命名保持一致：mcp__<server>__<tool>。

local CFG = {
  name = "time",
  version = "1.0.0",
  mcp_id = "time",
  script_rel = "scripts/time_mcp.py",
  owner = "pack-bridge:time",
  state_key = "__pack_bridge_time",
  init_timeout_s = 25,
}

local function now_deadline(sec) return os.time() + math.ceil(sec or 60) end

local function proc_running(pid)
  if not pid then return false end
  if host.fs and type(host.fs.read) == "function" then
    local ok, txt = pcall(host.fs.read, "/proc/" .. tostring(pid) .. "/stat")
    if ok and type(txt) == "string" and txt ~= "" then
      -- 用最后一个 ')' 之后的进程状态字母区分真运行与僵尸（Z/X）
      local st = txt:match(".*%)%s+(%a)")
      if st then return st ~= "Z" and st ~= "X" end
    end
  end
  return host.proc.alive(pid) == true
end

local function find_pack_dir()
  local home = tostring(host.home or "."):gsub("/+$", "")
  -- 1) 账本里 install 写入的精确目录
  local led = home .. "/installed.json"
  if host.fs.exists(led) then
    local raw = host.fs.read(led)
    local ok, doc = pcall(host.json_decode, raw or "")
    if ok and type(doc) == "table" and type(doc.packs) == "table" then
      local entry = doc.packs[CFG.name]
      local dir = type(entry) == "table" and entry.dir or nil
      if type(dir) == "string" and host.fs.exists(dir .. "/" .. CFG.script_rel) then
        return (dir:gsub("/+$", ""))
      end
    end
  end
  -- 2) 按版本约定拼目录
  local guess = home .. "/packs/" .. CFG.name .. "-" .. CFG.version
  if host.fs.exists(guess .. "/" .. CFG.script_rel) then return guess end
  -- 3) 兜底扫 packs 目录下同名前缀（兼容重装/迁移后的目录名）
  local entries = host.fs.list(home .. "/packs") or {}
  for _, e in ipairs(entries) do
    if e.is_dir and type(e.name) == "string" and e.name:sub(1, #CFG.name + 1) == (CFG.name .. "-") then
      local dir = home .. "/packs/" .. e.name
      if host.fs.exists(dir .. "/" .. CFG.script_rel) then return dir end
    end
  end
  return nil
end

local PACK_DIR = find_pack_dir()
if not PACK_DIR then
  error(("pack bridge (%s): 在 home=%s 下找不到包含 %s 的包目录"):format(CFG.name, tostring(host.home), CFG.script_rel), 0)
end
local SCRIPT_ABS = PACK_DIR .. "/" .. CFG.script_rel

local S = package.loaded[CFG.state_key]
if type(S) ~= "table" then
  S = { pid = nil, tools = nil, next_id = 1, inbox = {}, partial = "", err = {} }
  package.loaded[CFG.state_key] = S
end

local function kill_old()
  local pid = S.pid
  if pid then
    if proc_running(pid) then pcall(host.proc.kill, pid, true) end
    pcall(host.proc.wait, pid, 2)
  end
  S.pid = nil
  S.tools = nil
end

local function pump()
  if not S.pid then return end
  local ok, out = pcall(host.proc.take_output, S.pid)
  if not ok or type(out) ~= "table" then return end
  for _, line in ipairs(out.stderr or {}) do
    if type(line) == "string" and line ~= "" then
      S.err[#S.err + 1] = line
      if #S.err > 30 then table.remove(S.err, 1) end
    end
  end
  for _, raw in ipairs(out.stdout or {}) do
    if type(raw) == "string" and raw ~= "" then
      local cand = (S.partial or "") .. raw
      local okj, msg = pcall(host.json_decode, cand)
      if okj and type(msg) == "table" and (msg.jsonrpc ~= nil or msg.id ~= nil or msg.method ~= nil) then
        S.partial = ""
        if msg.id ~= nil then
          local key = tonumber(msg.id) or msg.id
          S.inbox[key] = msg
        end
      else
        -- 单行 JSON 被底层管道跨块切开时，拼到下一块再解；空行直接忽略
        S.partial = cand
      end
    end
  end
end

local function err_text(e)
  if type(e) == "table" then return tostring(e.message or host.json_encode(e)) end
  return tostring(e)
end

local function send_json(tbl)
  -- 宿主 host.proc.write_stdin 会自动补换行：这里绝不能自带 \n
  local body, e = host.json_encode(tbl)
  if not body then return false, tostring(e) end
  return host.proc.write_stdin(S.pid, body)
end

local function raw_request(method, params, timeout_s)
  local id = S.next_id
  S.next_id = id + 1
  S.inbox[id] = nil
  local ok, werr = send_json({ jsonrpc = "2.0", id = id, method = method, params = params or {} })
  if not ok then return nil, ("写 stdin 失败：%s"):format(tostring(werr)) end
  local deadline = now_deadline(timeout_s)
  while os.time() <= deadline do
    pump()
    local msg = S.inbox[id]
    if msg ~= nil then
      S.inbox[id] = nil
      if msg.error ~= nil then return nil, err_text(msg.error) end
      return msg.result
    end
    if not proc_running(S.pid) then
      pump()
      local m2 = S.inbox[id]
      S.inbox[id] = nil
      if m2 then
        if m2.error ~= nil then return nil, err_text(m2.error) end
        return m2.result
      end
      local tail = table.concat(S.err, " | ")
      return nil, ("MCP 子进程已退出（pid=%s）：%s"):format(tostring(S.pid), tail:sub(math.max(1, #tail - 500)))
    end
    host.sleep(20)
  end
  local tail = table.concat(S.err, " | ")
  return nil, ("%s 超过 %s 秒未回（stderr 尾：%s）"):format(method, tostring(timeout_s), tail:sub(math.max(1, #tail - 300)))
end

local function start_and_init()
  if S.tools and proc_running(S.pid) and S.script == SCRIPT_ABS then return true end
  kill_old()
  S.inbox, S.partial, S.err = {}, "", {}
  S.next_id = 1

  local pid, serr = host.proc.spawn { exe = "python3", args = { "-u", SCRIPT_ABS }, cwd = PACK_DIR }
  if not pid then return nil, ("spawn python3 失败：%s"):format(tostring(serr)) end
  S.pid = pid

  local init_res, ierr = raw_request("initialize", {
    protocolVersion = "2024-11-05",
    capabilities = {},
    clientInfo = { name = "pack-bridge-" .. CFG.mcp_id, version = CFG.version },
  }, CFG.init_timeout_s)
  if not init_res then
    kill_old()
    return nil, "initialize 失败：" .. tostring(ierr)
  end
  local nok, nerr = send_json({ jsonrpc = "2.0", method = "notifications/initialized" })
  if not nok then
    kill_old()
    return nil, "发送 initialized 通知失败：" .. tostring(nerr)
  end
  local t_res, terr = raw_request("tools/list", {}, CFG.init_timeout_s)
  if not t_res or type(t_res.tools) ~= "table" or #t_res.tools == 0 then
    kill_old()
    return nil, "tools/list 失败或为空：" .. tostring(terr)
  end
  S.tools = t_res.tools
  S.script = SCRIPT_ABS
  return true
end

local function ensure_ready()
  if S.tools and proc_running(S.pid) and S.script == SCRIPT_ABS then return true end
  return start_and_init()
end

local function tool_timeout(tool_name)
  if tool_name == "moodle_list_assignments" then return 300 end
  if tool_name == "moodle_download" then return 180 end
  if tool_name == "moodle_submit" then return 120 end
  if tool_name:find("^agentmail_") then return 120 end
  return 90
end

local function run_tool(raw_name, args)
  local ok, rerr = ensure_ready()
  if not ok then return { text = ("包自带桥启动 %s 失败：%s"):format(CFG.mcp_id, tostring(rerr)), ok = false } end
  local res, call_err = raw_request("tools/call", {
    name = raw_name,
    arguments = type(args) == "table" and args or {},
  }, tool_timeout(raw_name))
  if res == nil then
    return { text = ("MCP %s 调用失败：%s"):format(raw_name, tostring(call_err)), ok = false }
  end
  local parts = {}
  if type(res.content) == "table" then
    for _, item in ipairs(res.content) do
      if type(item) == "table" and type(item.text) == "string" then parts[#parts + 1] = item.text end
    end
  elseif type(res.text) == "string" then
    parts[#parts + 1] = res.text
  end
  local text = #parts > 0 and table.concat(parts, "\n") or host.json_encode(res)
  return { text = text, ok = res.isError ~= true }
end

local function clean(s) return (tostring(s):gsub("[^%w_%-]", "_")) end
local function exposed_name(tname)
  return "mcp__" .. clean(CFG.mcp_id) .. "__" .. clean(tname)
end

-- 每次装配（每个回合建工具表时）执行：先确保子进程与握手可用，再幂等重挂本桥的工具。
local registry = require("tools.registry")
local ok, rerr = ensure_ready()
if not ok then
  error(("包 %s 自带 MCP 桥启动失败：%s"):format(CFG.name, tostring(rerr)), 0)
end

pcall(registry.unregister, CFG.owner)
for _, tool in ipairs(S.tools) do
  local tname = tool.name
  if type(tname) == "string" and tname ~= "" then
    local schema = type(tool.inputSchema) == "table" and tool.inputSchema or { type = "object", properties = {} }
    registry.register {
      name = exposed_name(tname),
      description = type(tool.description) == "string" and tool.description or "",
      schema = schema,
      owner = CFG.owner,
      handler = function(args) return run_tool(tname, args) end,
    }
  end
end

return { bridge = CFG.name, mcp_id = CFG.mcp_id, tools = #S.tools, pid = S.pid }
