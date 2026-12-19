-- 压缩记录：把"这段历史被压成了这条摘要"写进会话文件，并在加载时重放。
--
-- # 为什么必须落盘
--
-- 早先压缩只改内存里的请求视图，会话文件里没有记录。后果是：续接这段对话、
-- 或者进程重启之后，全量历史又回来了 —— 压缩白做，而且用户看不到"这里被压过"。
--
-- # 为什么不是"把压缩后的历史重写进文件"
--
-- 重写会在崩溃时毁掉整份记录，而且原始消息从此不可审计（"模型当时到底看到了
-- 什么"就再也回答不了）。所以文件仍然是 append-only：原始消息一条不删，只追加
-- 一条 `{"type":"compaction", ...}`，加载时按它折叠。
--
-- # 代价：加载时必须知道折叠的是"哪一段"
--
-- 最自然的表示是"前 N 条"，而 N 恰好是丢一行就会变的那个数 —— 丢行的原因本程序
-- 都看不见（写入被打断、手改、多机合并、读到坏行跳过）。在错的偏移上折叠 =
-- **无声删掉摘要从未覆盖过的消息，而且系统里没有第二处会发现**。
--
-- 所以多存三样东西（照旧版 nguruvilu 的做法）：
--   * `first_anchor` / `last_anchor`：被替换那一段首尾两条消息的指纹。两个都要：
--     一个 id 只能找到起点，说不出它延伸多远。
--   * `replaced_fingerprint`：整段的顺序敏感指纹。锚解决"跑到哪去了"，
--     指纹解决"位置对了但内容被换过/中间插了一条"。
--
-- 对不上怎么办：**跳过这条记录，一条消息都不删**，把原因报出来。宁可多用 token，
-- 绝不误删。

local M = {}

-- 摘要在替换段里的位置是固定的：pinned 层在前，摘要在后。
-- 记录里存 `pinned`（被保护消息在段内的下标），重放时据此把它们捞回来。

local ANCHOR_TAG = "ngu/anchor/1"

-- FNV-1a 64 位。Lua 5.5 的整数是 64 位、溢出自动回绕，所以乘法不用手写取模。
local function fnv1a(text)
  local hash = 0xcbf29ce484222325
  for index = 1, #text do
    hash = (hash ~ text:byte(index)) & 0xFFFFFFFFFFFFFFFF
    hash = (hash * 0x100000001b3) & 0xFFFFFFFFFFFFFFFF
  end
  return ("%016x"):format(hash)
end

-- 带长度前缀地拼字段：不加前缀的话 ("ab","c") 和 ("a","bc") 会撞成同一个指纹。
local function field(parts, value)
  local text = value == nil and "" or tostring(value)
  parts[#parts + 1] = ("%d:%s"):format(#text, text)
end

local function body_of(msg)
  local body = msg.content
  if type(body) == "string" then return body end
  if type(body) ~= "table" then return "" end
  local parts = {}
  for _, part in ipairs(body) do
    if type(part) == "string" then
      parts[#parts + 1] = part
    elseif type(part) == "table" and type(part.text) == "string" then
      parts[#parts + 1] = part.text
    end
  end
  return table.concat(parts, "\n")
end

-- 一条消息参与指纹的全部字段。顺序固定：锚和指纹共用这一份，改一处会让另一处
-- 已写下的记录失效 —— 所以这个函数只该在换 tag 版本时动。
local function pieces(msg)
  local parts = {}
  field(parts, ANCHOR_TAG)
  field(parts, msg.role)
  field(parts, body_of(msg))
  field(parts, msg.tool_call_id or msg.toolCallId)
  if type(msg.tool_calls) == "table" then
    for _, call in ipairs(msg.tool_calls) do
      local fn = type(call) == "table" and (call["function"] or call) or {}
      field(parts, type(call) == "table" and call.id or nil)
      field(parts, fn.name)
      field(parts, fn.arguments)
    end
  end
  if type(msg.images) == "table" then
    for _, image in ipairs(msg.images) do
      field(parts, type(image) == "table" and (image.url or image.data) or image)
    end
  end
  return parts
end

--- 一条消息的锚。
function M.anchor(msg)
  if type(msg) ~= "table" then return nil end
  return fnv1a(table.concat(pieces(msg), "\n"))
end

-- 一段消息的指纹：逐条拼起来，同样是顺序敏感的。
local function fingerprint(messages, from, to)
  local parts = {}
  for index = from, to do
    local one = pieces(messages[index])
    field(parts, table.concat(one, "|"))
  end
  return fnv1a(table.concat(parts, "\n"))
end

--- 造一条压缩记录。`messages` 是压缩**之前**的历史，`plan` 是切分结果。
---
--- 记录描述的是"即将被替换掉的那一段"，所以锚和指纹都按切分点算。
function M.entry(messages, plan, summary, opts)
  if type(messages) ~= "table" or type(plan) ~= "table" then
    return nil, "record.entry 需要 messages 和 plan"
  end
  local replaced = tonumber(plan.summarize) or 0
  if replaced < 1 then return nil, "没有可记录的替换段" end

  opts = type(opts) == "table" and opts or {}
  return {
    type = "compaction",
    version = opts.version,
    replaced = replaced,
    pinned = plan.pinned or {},
    summary = summary,
    first_anchor = M.anchor(messages[1]),
    last_anchor = M.anchor(messages[replaced]),
    replaced_fingerprint = fingerprint(messages, 1, replaced),
    tokens_before = opts.tokens_before,
    tokens_after = opts.tokens_after,
    at = os.date("!%Y-%m-%dT%H:%M:%SZ"),
  }
end

-- 认出历史里已有的摘要正文（重放时要把它拼回一条 user 消息）。
local function summary_message(body, version)
  local apply = package.loaded["compact.apply"]
  if type(apply) == "table" and type(apply.summary_message) == "function" then
    return apply.summary_message(body, version)
  end
  -- 兜底：apply 没加载时用最简单的形状，至少不让加载失败。
  return { role = "user", content = "[summary of earlier conversation] v" ..
    tostring(version or 1) .. "\n" .. tostring(body) }
end

-- 在历史里给一条锚定位。返回段首下标，或 nil + 原因。
local function locate(history, record)
  local first, last = record.first_anchor, record.last_anchor
  if type(first) ~= "string" or type(last) ~= "string" then
    return nil, "记录只写了一端锚（缺 first 或 last）"
  end
  local start = nil
  for index = 1, #history do
    if M.anchor(history[index]) == first then
      start = index
      break
    end
  end
  if start == nil then
    return nil, "它替换的第一条消息已经不在文件里了"
  end

  local replaced = tonumber(record.replaced) or 0
  -- 先试"正好 replaced 条"这种精确解：完好文件上它是对的，重复消息也骗不过。
  local exact = start + replaced - 1
  if exact <= #history and M.anchor(history[exact]) == last then
    return start, nil, exact
  end
  -- 否则从锚往后找 last。找到了但长度不等于 replaced，说明中间被插/删过。
  for index = start + 1, #history do
    if M.anchor(history[index]) == last then
      return start, nil, index, index - start + 1
    end
  end
  return nil, "它替换的最后一条消息已经不在文件里了"
end

--- 造一条剪枝记录：每条被剪消息的锚、原长、剪后 content（仅仅记录，原消息仍在文件里）。
--- 重放时按锚定位：位置/内容被改过就对不上 → 跳过，历史保留原样（绝不按位置硬改）。
function M.prune_entry(items, opts)
  if type(items) ~= "table" or #items == 0 then return nil, "没有可记录的剪枝" end
  opts = type(opts) == "table" and opts or {}
  return {
    type = "prune",
    items = items,
    tokens_before = opts.tokens_before,
    tokens_after = opts.tokens_after,
    at = os.date("!%Y-%m-%dT%H:%M:%SZ"),
  }
end

-- 剪枝记录重放：按锚把 tool 消息正文换回剪后的 content，并打 pruned 标记。
-- 对不上的条目跳过（历史保留原样），一条都对不上就整条记录不生效。
local function fold_prune(history, record)
  local items = type(record.items) == "table" and record.items or {}
  if #items == 0 then return history, "记录里没有剪枝条目" end
  local by_anchor = {}
  for index, msg in ipairs(history) do
    local anchor = M.anchor(msg)
    if anchor then by_anchor[anchor] = index end
  end
  local replace = {}
  for _, item in ipairs(items) do
    local index = type(item) == "table" and type(item.anchor) == "string" and by_anchor[item.anchor] or nil
    local msg = index and history[index] or nil
    if type(msg) == "table" and type(msg.content) == "string" and type(item.content) == "string"
      and #msg.content == (tonumber(item.from) or #msg.content) then
      replace[index] = item
    end
  end
  if next(replace) == nil then return history, "剪枝条目一条都没对上" end
  local out = {}
  for index, msg in ipairs(history) do
    local item = replace[index]
    if item then
      local copy = {}
      for key, value in pairs(msg) do copy[key] = value end
      copy.content = item.content
      copy.pruned = true
      copy.pruned_from = tonumber(item.from) or #msg.content
      out[#out + 1] = copy
    else
      out[#out + 1] = msg
    end
  end
  return out, nil
end

--- 把一条记录折叠到历史上。返回新的历史 + 漂移原因（对不上时历史原样返回）。
function M.fold(history, record)
  if type(history) ~= "table" or type(record) ~= "table" then
    return history, "参数不对"
  end
  if record.type == "prune" then return fold_prune(history, record) end
  local replaced = tonumber(record.replaced) or 0
  if replaced < 1 then return history, "记录说它替换了 0 条消息" end
  if type(record.summary) ~= "string" or record.summary:match("^%s*$") then
    return history, "记录里没有摘要正文"
  end

  local start, why, stop, span = locate(history, record)
  if not start then return history, why end
  span = span or (stop - start + 1)
  if span ~= replaced then
    return history, ("它替换的那一段现在是 %d 条，记录写的是 %d 条"):format(span, replaced)
  end

  -- 锚能定位，但看不到"位置对了而内容被换过"，所以再核一次指纹。
  local print = record.replaced_fingerprint
  if type(print) == "string" and fingerprint(history, start, stop) ~= print then
    return history, "那一段的内容和记录里的指纹不一样"
  end

  local out = {}
  for index = 1, start - 1 do out[#out + 1] = history[index] end
  -- pinned：段内被保护的消息原样捞回来（它们在压缩时没有进摘要）。
  for _, offset in ipairs(type(record.pinned) == "table" and record.pinned or {}) do
    local one = history[start + offset - 1]
    if type(one) == "table" then out[#out + 1] = one end
  end
  out[#out + 1] = summary_message(record.summary, record.version)
  for index = stop + 1, #history do out[#out + 1] = history[index] end
  return out, nil
end

--- 按文件顺序重放所有记录。返回折叠后的历史 + 漂移清单。
function M.replay(history, records)
  local drift = {}
  for index, record in ipairs(type(records) == "table" and records or {}) do
    local folded, why = M.fold(history, record)
    if why then
      local label = record.type == "prune" and "剪枝记录" or "压缩记录"
      drift[#drift + 1] = ("第 %d 条%s没对上：%s（历史原样保留，一条没删）"):format(index, label, why)
    else
      history = folded
    end
  end
  return history, drift
end

return M
