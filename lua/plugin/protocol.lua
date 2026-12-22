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

-- 一条帧的上限（字节）。插件是别人写的进程：一个把调试信息打进 stdout 的 bug
-- 循环会一直往内核的 inbox 里塞整行 JSON，那些字节最后都会进内存。超限的行丢掉
-- 并在错误里说出来 —— 静默吃掉和让它撑爆内存一样难查，但后者救不回来。
local MAX_FRAME = 1024 * 1024
-- inbox 里最多堆几帧。等的是 frame.id 那一帧，别的帧（前一次调用的迟到回复、
-- 通知）留着只会越堆越多。超了丢最老的，不是丢新的：新的更可能是这次要等的。
local MAX_PENDING = 256

-- describe 的等待秒数。以前写死 5 秒，理由是宿主回调在 Lua 阻塞期间不触发、
-- 与其等满 60 秒不如快快地说清楚。轮询（take_output）之后那个理由不成立了，
-- 而 5 秒对 Windows 上起一个 python/Node 解释器是够呛的（实测插件的 describe
-- 往返要 6～12 秒）。30 秒够解释器起来，又不至于让"插件没在听"挂住一次启动。
local DESCRIBE_TIMEOUT = 30
-- 一次工具调用的默认等待。调用方（pack.load）会拿 `plugin_timeout_secs` 覆盖它。
local CALL_TIMEOUT = 5

-- 超时的语义：`timeout` 是秒数；nil 用默认值；**0 或负数 = 不限时**。
-- 0 是"用户不设上限"，不是"立刻超时"——设置里 `plugin_timeout_secs = 0` 这种
-- 写法在别的地方也是这个意思（catalog 的 retry 次数等）。守到插件回话或者它
-- 退出为止，两条路都有尽头，所以不会真的永远挂着。
local function timeout_of(timeout, fallback)
  local value = tonumber(timeout)
  if value == nil then value = fallback end
  if value <= 0 then return nil end
  return value
end

local function request(entry, frame, timeout, fallback)
  local sent = host.proc.write_stdin(entry.pid, host.json_encode(frame))
  if not sent then
    return nil, ("写不进插件 %q 的 stdin"):format(entry.id)
  end
  -- 超时的归一化只在这一处做：调用方可以传 nil（用默认值）、正数（秒数）、
  -- 0 或负数（不设上限）。以前这里是 `(timeout or 5) * 1000` —— 0 在 Lua 里是
  -- 真值，于是 `plugin_timeout_secs = 0` 一路传下来会变成"deadline 就是现在"，
  -- 调用当场报"0 秒内没有回答"，看起来像插件坏了。pack.load 那一侧做过一次
  -- 迂回（把 0 换成 2 百万秒），但别的调用方（探针、包里的 Lua、宿主桥）传 0
  -- 照样会炸 —— 所以语义必须落在本函数里，别指望每个调用方都替我们翻译。
  local limit = timeout_of(timeout, fallback or CALL_TIMEOUT)
  -- 「不设上限」这条路的出口只有两个：插件回话，或者它退出（下面的 `alive`）。
  -- 宿主没装 `proc.alive` 时第二个出口不存在，nil 会变成一个真的死循环 —— 那种
  -- 情况下宁可退回默认等待：卡着不回答至少报得出来。
  --
  -- `alive` 先取成局部量：以前循环里直接写 `host.proc.alive(pid)`，宿主少装这个
  -- 函数时整个调用会炸在"调用 nil"，而报出来的那句话跟插件、跟超时都没关系。
  local alive = type(host.proc.alive) == "function" and host.proc.alive or nil
  if limit == nil and alive == nil then
    limit = fallback or CALL_TIMEOUT
  end
  local deadline = limit and (host.now() + limit * 1000) or nil
  local stderr_seen = {}
  local dropped, too_big = 0, 0
  while deadline == nil or host.now() < deadline do
    -- 主动把宿主缓冲里的新行取回来。
    --
    -- 以前这里只等 `on_stdout` 回调填 inbox，而宿主写明了回调在 Lua 阻塞期间
    -- 不会触发 —— 于是插件永远"不应答"，看起来像它死了。改成轮询之后，这条路
    -- 才真的通。
    if type(host.proc.take_output) == "function" then
      local got = host.proc.take_output(entry.pid)
      if type(got) == "table" then
        for _, line in ipairs(got.stdout or {}) do
          if type(line) == "string" and #line > MAX_FRAME then
            too_big = too_big + 1
          else
            local ok, decoded = pcall(host.json_decode, line)
            if ok and type(decoded) == "table" then
              entry.inbox[#entry.inbox + 1] = decoded
              if #entry.inbox > MAX_PENDING then
                table.remove(entry.inbox, 1)
                dropped = dropped + 1
              end
            end
          end
        end
        for _, line in ipairs(got.stderr or {}) do
          if #stderr_seen < 8 then stderr_seen[#stderr_seen + 1] = line end
        end
      end
    end
    for index, message in ipairs(entry.inbox) do
      if message.op == frame.op and message.id == frame.id then
        table.remove(entry.inbox, index)
        return message
      end
    end
    if alive and not alive(entry.pid) then
      local tail = #stderr_seen > 0 and ("；它说：" .. table.concat(stderr_seen, " / ")) or ""
      return nil, ("插件 %q 已退出%s"):format(entry.id, tail)
    end
    host.sleep(5)
  end
  local notes = {}
  if #stderr_seen > 0 then
    notes[#notes + 1] = "它的 stderr：" .. table.concat(stderr_seen, " / ")
  end
  if too_big > 0 then
    notes[#notes + 1] = ("%d 帧超过 %d 字节上限被丢掉"):format(too_big, MAX_FRAME)
  end
  if dropped > 0 then
    notes[#notes + 1] = ("%d 帧因堆不下被挤掉"):format(dropped)
  end
  -- 措辞按有没有上限分两种：`limit == nil` 时打一句"在 0 秒内"是假的 —— 那是
  -- "不设上限"，而不是"零秒就超时"，两种读法对应完全不同的排查方向。
  local span = limit and ("在 %s 秒内"):format(tostring(limit)) or "在不设上限的等待里"
  return nil, ("插件 %q %s没有回答 %s%s"):format(entry.id, span, frame.op,
    #notes > 0 and ("；" .. table.concat(notes, "；")) or "")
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
    -- 不装 on_stdout：唯一的消费者是下面的轮询，装了反而会在"Lua 恰好没阻塞"
    -- 的时刻重复投递同一行。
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

  -- describe 的等待：`spec.timeout` 给了就按它（0 = 不限时，见 `timeout_of`），
  -- 否则用 `DESCRIBE_TIMEOUT`。以前这里写 `spec.timeout or 30`，和上面那句
  -- "超时压到 5 秒"的注释互相打脸 —— 两处只有一处是真的，看到的人不知道该信谁。
  -- 现在注释、常量、调用三方说的是同一个数。
  local described, err = request(entry, { op = "describe", id = 0 },
    spec.timeout, DESCRIBE_TIMEOUT)
  if not described then
    running[id] = nil
    pcall(host.proc.kill, pid, true)
    return nil, ("插件 %q 没能应答 describe：%s"):format(id, tostring(err))
  end
  entry.tools = described.tools or {}
  entry.panels = described.panels or {}
  return entry
end

function M.next_id(entry)
  entry.seq = entry.seq + 1
  return entry.seq
end

--- 调插件的一个工具。返回 `结果` 或 `nil, 原因`。
---
--- 原因要原样带出去：以前这里统一回一句"插件没有回答"，于是"超时 5 秒"、
--- "它退出了，stderr 说 xxx"、"它回了一个 error 帧"三种完全不同的病因在下游
--- 长成同一句话，维护的人只能去猜。`request` 已经写好了那个原因，这里别丢。
function M.call(id, tool, args, timeout)
  local entry = running[id]
  if not entry then
    return nil, ("插件 %q 没在跑"):format(tostring(id))
  end
  local reply, why = request(entry, {
    op = "call",
    id = M.next_id(entry),
    tool = tool,
    args = args or {},
  }, timeout)
  if not reply then
    return nil, ("插件 %q 的 %s 没有回答：%s"):format(tostring(id), tostring(tool),
      tostring(why))
  end
  -- 错误帧的形状容两种：`error = "文本"` 和 `error = { message = "…" }`。
  -- 错误回传要能在下游原样打印；把表 tostring 成 "table: 0x…" 等于没说话。
  if reply.error ~= nil then
    local text = reply.error
    if type(text) == "table" then
      text = text.message or text.error or host.json_encode(text)
    end
    return nil, tostring(text)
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
  local reply, why = request(entry, frame)
  if not reply then
    return nil, ("插件 %q 的 state 没有回答：%s"):format(tostring(id), tostring(why))
  end
  if reply.error ~= nil then
    local text = type(reply.error) == "table"
      and (reply.error.message or host.json_encode(reply.error)) or reply.error
    return nil, tostring(text)
  end
  -- `value = false` / `0` 是真答案，不是"没给"：`or` 会把它们当成缺值吞掉，
  -- 于是"写 false 成功了"读回来变成 `true`（reply.ok）。有 value 就用 value。
  if reply.value ~= nil then return reply.value end
  return reply.ok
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
