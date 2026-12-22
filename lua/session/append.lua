-- 追加消息到 <home>/sessions/<id>.jsonl。
--
-- tool 结果不能无条件写在末尾：OpenAI 兼容接口要求 assistant 的 tool_calls 后面紧跟
-- 它的 tool 结果，旧版就是无条件 append 才回 400 的。文件是 append-only，所以能做的
-- 只有"在批内排好顺序"和"排在末尾那组后面"；排不回原位就报错，不写进一个错掉的历史。

local M = {}

-- 落盘行都带 type，read/list 靠它把消息和 header/injection/stats 分开；调用方手里
-- 的消息本体不加这个字段。
local function record(message)
  local copy = {}
  for key, value in pairs(message) do
    copy[key] = value
  end
  copy.type = "message"
  return copy
end

local function calls_of(message)
  local calls = type(message) == "table" and message.tool_calls
  if type(calls) == "table" then
    return calls
  end
  return {}
end

local function answered_in(history)
  local out = {}
  for _, message in ipairs(history) do
    if message.role == "tool" then
      out[message.tool_call_id] = true
    end
  end
  return out
end

-- 末尾那组还没补齐的 assistant：它就在文件最末，所以这批里的结果放在批首，落盘后
-- 正好紧跟在它后面。
local function open_group(history, answered)
  local index = #history
  while index > 0 and history[index].role == "tool" do
    index = index - 1
  end
  if index == 0 then
    return nil
  end
  for _, call in ipairs(calls_of(history[index])) do
    if not answered[call.id] then
      return index
    end
  end
end

-- 这一批的落盘顺序。返回 nil, err 表示结果排不回原位。
local function arrange(history, batch)
  local pending, plain = {}, {}
  for _, message in ipairs(batch) do
    if type(message) ~= "table" or type(message.role) ~= "string" then
      return nil, "session.append: 消息数组里混进了不是消息的东西"
    end
    if message.role == "tool" then
      local id = message.tool_call_id
      if type(id) ~= "string" or id == "" then
        return nil, "session.append: tool 消息没有 tool_call_id，没法和调用对上"
      end
      if pending[id] then
        return nil, ("session.append: %s 有不止一条结果"):format(id)
      end
      pending[id] = message
    else
      plain[#plain + 1] = message
    end
  end

  local answered = answered_in(history)
  local open = open_group(history, answered)
  local out = {}

  local function take(calls)
    for _, call in ipairs(calls) do
      local message = pending[call.id]
      if message then
        pending[call.id] = nil
        out[#out + 1] = message
      end
    end
  end

  if open then
    take(calls_of(history[open]))
  end
  for _, message in ipairs(plain) do
    out[#out + 1] = message
    take(calls_of(message))
  end

  local leftover = next(pending)
  if leftover then
    return nil, ("session.append: %s 的结果插不回原位，只能接在末尾那组 tool_calls 后面")
      :format(leftover)
  end

  -- 这一批要把那组闭合了，却把话接在没补齐的 tool_calls 后面：写下去就是 400 的形状。
  if open and #plain > 0 then
    local got = {}
    for _, message in ipairs(out) do
      if message.role == "tool" then
        got[message.tool_call_id] = true
      end
    end
    for _, call in ipairs(calls_of(history[open])) do
      if not answered[call.id] and not got[call.id] then
        return nil, ("session.append: 第 %d 条的 tool_calls 还没补齐，后面接不了别的消息")
          :format(open)
      end
    end
  end
  return out
end

local function path_of(session)
  local home = host.home
  if type(home) ~= "string" or home == "" then
    error("session.append: 没有 home 目录，宿主没给 host.home", 3)
  end
  local id = session.id
  if type(id) ~= "string" or id == "" or id:find("[/\\]") then
    error("session.append: 会话 id 不是一个裸文件名", 3)
  end
  return home .. "/sessions/" .. id .. ".jsonl"
end

--- 追加一批消息，并把它们接到 `session.messages` 后面。
---
--- `session.messages` 必须是完整历史（`session.load` 拿到的那个）：结果能不能接在
--- 发起它的那条后面，只有看全量历史才答得对。写完内存跟着走，否则连着两次 append
--- 时第二次看不到第一次留下的 tool_calls。
function M.append(session, messages)
  if type(session) ~= "table" then
    error("session.append: 第一个参数必须是一个会话", 2)
  end
  if type(messages) ~= "table" then
    error("session.append: 第二个参数必须是消息数组", 2)
  end
  if #messages == 0 then
    return true
  end

  local history = session.messages
  if type(history) ~= "table" then
    -- 没有 messages 说明传进来的根本不是会话，是调用方的 bug，不是运行期状况。
    error("session.append: 会话没有 messages 数组，传进来的不是 session.load 的结果", 2)
  end

  local ordered, arrange_err = arrange(history, messages)
  if not ordered then
    return nil, arrange_err
  end

  local path = path_of(session)
  -- 没有 header 的文件 list 认不出来，别用一条孤儿消息造一个。
  if not host.fs.exists(path) then
    return nil, ("session.append: %s 不存在，会话没建过"):format(path)
  end

  local chunk = {}
  for _, message in ipairs(ordered) do
    local line, encode_err = host.json_encode(record(message))
    if not line then
      return nil, ("session.append: 编码失败：%s"):format(tostring(encode_err))
    end
    chunk[#chunk + 1] = line .. "\n"
  end

  -- 一次 append 写完整批：中途崩掉留在文件里的是若干完整行，不会是一条半行。
  local wrote, write_err = host.fs.append(path, table.concat(chunk))
  if not wrote then
    return nil, ("session.append: 写不了 %s：%s"):format(path, tostring(write_err))
  end

  -- 落盘成功才动内存：写失败时调用方的历史必须还是上一版，否则下一次请求会带上一条
  -- 磁盘上没有的消息。
  for _, message in ipairs(ordered) do
    history[#history + 1] = message
  end
  return true
end

--- 流式中间态落盘：把"现在攒到哪儿了"覆盖写进 `sessions/<id>.partial`。
---
--- 事件驱动：loop 每攒够 ~400 字调一次（不是定时器，也不是"检测到文件变了再写"）。
--- 覆盖写而不是 append：累计文本每 400 字写一遍，append 会让长答案把 jsonl 撑成
--- O(n²)（实测 12 条 partial 就多出十几 KB）。读的一方（host/session_read.rs）
--- 见到同一 turn 的最终 assistant 消息就把草稿作废；收尾时 cli/run.lua 把它删掉。
function M.partial(session, turn, text, thinking)
  if type(session) ~= "table" or type(session.id) ~= "string" or session.id == "" then
    return nil, "session.partial: 第一个参数必须是一个会话"
  end
  -- id 要拼进路径：`path_of`（jsonl 那条）早就拦了 `[/\\]`，这里漏了 ——
  -- 审计实测 `session.id = "../../escape-p2"` 会把 `.partial` 写到 home 外。
  if session.id:find("[/\\]") or session.id:find("%.%.") then
    return nil, ("session.partial: 会话 id 里有路径成分：%q"):format(session.id)
  end
  if type(turn) ~= "string" or turn == "" then
    return nil, "session.partial: turn 必须是非空字符串"
  end
  local payload = { turn = turn, text = type(text) == "string" and text or "", at = os.time() }
  if type(thinking) == "string" and thinking ~= "" then payload.thinking = thinking end
  local encoded, encode_err = host.json_encode(payload)
  if type(encoded) ~= "string" then
    return nil, ("session.partial: 编码失败：%s"):format(tostring(encode_err))
  end
  local path = (host.home or ".") .. "/sessions/" .. session.id .. ".partial"
  local wrote, write_err = host.fs.write(path, encoded)
  if not wrote then return nil, ("session.partial: 写不了 %s：%s"):format(path, tostring(write_err)) end
  return true
end

return M
