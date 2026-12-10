-- 进程插件协议：一个插件是一个子进程，一行一个 JSON。
--
-- # 为什么是 JSON 行，不是 CBOR
--
-- 任何语言 `print` 一行就能接上，这是跨语言优势的根本。CBOR 省几个字节，
-- 但每种语言都要多一个库，插件作者会先用 Python 试，发现装不上就放弃了。
--
-- # 五种 op
--
-- `describe` 问它能贡献什么；`call` 调它的工具；`state` 读写内核状态；
-- `register` 让它在一条路由上插队；`next` 让它放行到下一层。
-- 后两个是"包能改内核"的全部机制。

local M = {}

local running = {}

local function request(entry, frame, timeout)
  local sent = host.proc.write_stdin(entry.pid, host.json_encode(frame))
  if not sent then
    return nil, ("写不进插件 %q 的 stdin"):format(entry.id)
  end
  local deadline = host.now() + (timeout or 5) * 1000
  while host.now() < deadline do
    for index, message in ipairs(entry.inbox) do
      if message.op == frame.op and message.id == frame.id then
        table.remove(entry.inbox, index)
        return message
      end
    end
    if not host.proc.alive(entry.pid) then
      return nil, ("插件 %q 已退出"):format(entry.id)
    end
    host.sleep(5)
  end
  return nil, ("插件 %q 在 %d 秒内没有回答 %s")
    :format(entry.id, timeout or 5, frame.op)
end

--- 起一个插件并问它有什么。
---
--- `describe` 一次就够：插件的工具表在它活着的时候不变，再问一遍只是多一次往返。
function M.start(spec)
  local id = spec.id or error("plugin.start 需要 id", 2)
  if running[id] then
    return running[id]
  end

  local inbox = {}
  local handle = host.proc.spawn {
    exe = spec.exe,
    args = spec.args or {},
    cwd = spec.cwd,
    env = spec.env,
    on_stdout = function(line)
      local ok, decoded = pcall(host.json_decode, line)
      if ok and type(decoded) == "table" then
        inbox[#inbox + 1] = decoded
      end
    end,
  }
  if not handle then
    return nil, ("起插件 %q 失败：%s"):format(id, tostring(spec.exe))
  end

  -- 宿主的 `host.proc.spawn` 返回的是 **pid 数字**（契约 §3.3 写的是 {pid=...}，
  -- 而 `mcp/client` 一直是按数字用的）。这里两种都收：形状猜错会让整条插件路
  -- 崩在一句"attempt to index a number value"上，而那句话看不出是形状问题。
  local pid = type(handle) == "number" and handle
    or (type(handle) == "table" and handle.pid or nil)
  if type(pid) ~= "number" then
    return nil, ("起插件 %q 失败：宿主没给 pid（拿到 %s）"):format(id, type(handle))
  end

  local entry = { id = id, pid = pid, inbox = inbox, seq = 0 }
  running[id] = entry

  -- 超时压到 5 秒，而且失败时说清**为什么**。
  --
  -- 进程插件靠 `on_stdout` 回调收 `describe` 的回复，而宿主自己写着
  -- （host/proc/mod.rs:112）："A callback cannot fire while Lua is blocked in a
  -- host call"。也就是说这个形态在当前的宿主上是做不到的 —— 与其让用户等满
  -- 60 秒再看到一句超时，不如 5 秒后直接说清楚。
  local described, err = request(entry, { op = "describe", id = 0 }, spec.timeout or 5)
  if not described then
    running[id] = nil
    pcall(host.proc.kill, pid, true)
    return nil, ("插件 %q 没能在 5 秒内应答 describe：%s。进程插件这条路在当前的宿主上"
      .. "还不通 —— 宿主的 stdout 回调在 Lua 阻塞期间不会触发；改用 MCP 形态"
      .. "（stdio:）可以跑通。"):format(id, tostring(err))
  end
  entry.tools = described.tools or {}
  entry.panels = described.panels or {}
  return entry
end

function M.next_id(entry)
  entry.seq = entry.seq + 1
  return entry.seq
end

--- 调插件的一个工具。
function M.call(id, tool, args, timeout)
  local entry = running[id]
  if not entry then
    return nil, ("插件 %q 没在跑"):format(tostring(id))
  end
  local reply = request(entry, {
    op = "call",
    id = M.next_id(entry),
    tool = tool,
    args = args or {},
  }, timeout)
  if not reply then
    return nil, "插件没有回答"
  end
  if reply.error then
    return nil, reply.error
  end
  return reply.result
end

--- 问插件一个问题（`state`），或者让它写一个值。
function M.state(id, key, value)
  local entry = running[id]
  if not entry then
    return nil, ("插件 %q 没在跑"):format(tostring(id))
  end
  local frame = { op = "state", id = M.next_id(entry), get = key }
  if value ~= nil then
    frame.get = nil
    frame.set = key
    frame.value = value
  end
  local reply = request(entry, frame)
  if not reply then
    return nil, "插件没有回答"
  end
  return reply.value or reply.ok
end

function M.stop(id, tree)
  local entry = running[id]
  if not entry then
    return true
  end
  running[id] = nil
  return host.proc.kill(entry.pid, tree ~= false)
end

function M.running()
  local ids = {}
  for id in pairs(running) do
    ids[#ids + 1] = id
  end
  table.sort(ids)
  return ids
end

function M.entry(id)
  return running[id]
end

return M
