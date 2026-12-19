-- 剪枝：把过大的工具回显换成"头 + 尾 + 指针"，不叫模型。
--
-- # 为什么这件事要单独一步，而且排在摘要前面
--
-- 真实的历史里，涨 token 的从来不是对话，是几次 `bash` 的几 MB 输出。摘要一次
-- 要花一次模型调用、并且**不可逆**；而把一条 5 MB 的回显换成"头 4000 字 + 尾
-- 1000 字 + 省略了多少字节"，既能立刻省掉绝大部分 token，又完全可逆（原文还在
-- 会话文件 / spill 文件里）。
--
-- 所以顺序是：**便宜的先做，量完还不够再叫模型**。
--
-- # 两条硬规矩（工具一多时特别重要）
--
-- 1) **保指针。** tools/spill 把大输出落盘时会在文本里留一行 `[full output: <path>]`：
--    那是"完整输出还能找回来"的唯一凭据。剪掉它 = 只剩"重跑那条命令"，而重跑可能
--    有副作用。所以剪枝会把指针行原样补回去，并告诉模型用 read 打开它。已经带指针
--    的消息（早就被折叠过）不再二次剪 —— 剪两次只会把还能用的说明也剪没。
-- 2) **保最近。** 最近 keep_recent（默认 8）条 tool 结果不动：那是模型手头正在用的
--    输出。只剪更早的、已经"用过"的回显。

local M = {}

-- 超过这个字节数的工具回显才值得剪。太短的回显剪出来的说明比正文还长。
local DEFAULT_PRUNE_CHARS = 8000

-- 最近这么多条 tool 消息不动。
local DEFAULT_KEEP_RECENT = 8

local function text_of(content)
  if type(content) == "string" then return content end
  return nil
end

local function boundary(text, at)
  at = math.min(math.max(at, 0), #text)
  while at < #text and text:byte(at + 1) >= 0x80 and text:byte(at + 1) < 0xC0 do
    at = at + 1
  end
  return at
end

local function spill_mod()
  local module = package.loaded["tools.spill"]
  if type(module) == "table" then return module end
  local ok, loaded = pcall(require, "tools.spill")
  return ok and type(loaded) == "table" and loaded or nil
end

-- 中间那段说明行。原文本带 spill 指针 → 把指针补回去（保留可找回性），
-- 否则只说"原文在会话文件里"。
local function note_of(original, omitted)
  local spill = spill_mod()
  local path = spill and type(spill.marker_of) == "function" and spill.marker_of(original) or nil
  if path then
    return ("\n…（内核剪掉了中间 %d 字节；完整输出在磁盘上：%s。需要细节就 read 打开它，别重跑那条命令）…\n%s")
      :format(omitted, path, spill.marker_line(path))
  end
  return ("\n…（内核剪掉了中间 %d 字节；原文在会话文件里，需要就重跑那条命令，或先 read 它的输出文件）…\n")
    :format(omitted)
end

local function clip(text, head_chars, tail_chars)
  local head = boundary(text, head_chars)
  local tail = boundary(text, #text - tail_chars) + 1
  if tail <= head then return text:sub(1, head) end
  return text:sub(1, head) .. note_of(text, tail - head - 1) .. text:sub(tail)
end

--- 把过大的工具回显剪短。返回 `new_messages, report`。
---
--- 只动 `role == "tool"` 且正文是字符串的消息：图片、结构化内容、以及用户自己
--- 说的话一概不碰。
---
--- `opts.head_chars` / `opts.tail_chars` / `opts.keep_recent` 默认取设置里的 `tool_output`
--- （这里由调用方传进来）。
--- 返回的 `report.pruned` 是被剪的消息数，`report.saved` 是省下来的字符数。
function M.prune(messages, opts)
  opts = type(opts) == "table" and opts or {}
  if type(messages) ~= "table" then return messages, { pruned = 0, saved = 0 } end

  local limit = tonumber(opts.limit) or DEFAULT_PRUNE_CHARS
  local head_chars = tonumber(opts.head_chars) or 4000
  local tail_chars = tonumber(opts.tail_chars) or 1000
  local keep_recent = math.tointeger(tonumber(opts.keep_recent)) or DEFAULT_KEEP_RECENT
  if keep_recent < 0 then keep_recent = 0 end
  -- 只留一条尾巴的余量：头尾加起来不能超过上限，否则"剪"完反而更长。
  head_chars = math.min(head_chars, limit - tail_chars)
  if head_chars < 0 then head_chars = 0 end

  -- 从后往前数 tool 消息：最近 keep_recent 条不动（模型手头正在用的输出不能剪）。
  local protected = {}
  local seen_tool = 0
  for index = #messages, 1, -1 do
    local msg = messages[index]
    if type(msg) == "table" and msg.role == "tool" then
      seen_tool = seen_tool + 1
      if seen_tool <= keep_recent then protected[index] = true end
    end
  end

  local out, pruned, saved = {}, 0, 0
  for index, msg in ipairs(messages) do
    local body = type(msg) == "table" and msg.role == "tool" and text_of(msg.content) or nil
    local skip = protected[index] == true
    if type(msg) == "table" and msg.pruned == true then skip = true end
    if body and not skip and #body > limit then
      local copy = {}
      for key, value in pairs(msg) do copy[key] = value end
      local shorter = clip(body, head_chars, tail_chars)
      copy.content = shorter
      -- 标记一下：这一条被剪过（同一进程/同一回合里不再剪）
      copy.pruned = true
      copy.pruned_from = #body
      out[index] = copy
      pruned = pruned + 1
      saved = saved + (#body - #shorter)
    else
      out[index] = msg
    end
  end
  return out, { pruned = pruned, saved = saved }
end

return M
