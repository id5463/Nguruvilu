-- 剪枝：把过大的工具回显换成"头 + 尾 + 指针"，不叫模型。
--
-- # 为什么这件事要单独一步，而且排在摘要前面
--
-- 真实的历史里，涨 token 的从来不是对话，是几次 `bash` 的几 MB 输出。摘要一次
-- 要花一次模型调用、并且**不可逆**；而把一条 5 MB 的回显换成"头 4000 字 + 尾
-- 1000 字 + 省略了多少字节"，既能立刻省掉绝大部分 token，又完全可逆（原文还在
-- 会话文件里，同一段历史下次还能重放）。
--
-- 所以顺序是：**便宜的先做，量完还不够再叫模型**。这一层做完重新测量一次，
-- 够用就不摘要了 —— 省一次调用，也少一次不可逆的历史改写。

local M = {}

-- 超过这个字节数的工具回显才值得剪。太短的回显剪出来的说明比正文还长。
local DEFAULT_PRUNE_CHARS = 8000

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

local function clip(text, head_chars, tail_chars)
  local head = boundary(text, head_chars)
  local tail = boundary(text, #text - tail_chars) + 1
  if tail <= head then return text:sub(1, head) end
  return ("%s\n…（内核剪掉了中间 %d 字节；完整输出在会话文件里，需要就重跑那条命令）…\n%s")
    :format(text:sub(1, head), tail - head - 1, text:sub(tail))
end

--- 把过大的工具回显剪短。返回 `new_messages, report`。
---
--- 只动 `role == "tool"` 且正文是字符串的消息：图片、结构化内容、以及用户自己
--- 说的话一概不碰 —— 剪掉用户的话是另一件事，得他自己同意。
---
--- `opts.head_chars` / `tail_chars` 默认取设置里的 `tool_output`。
--- 返回的 `report.pruned` 是被剪的消息数，`report.saved` 是省下来的字符数。
function M.prune(messages, opts)
  opts = type(opts) == "table" and opts or {}
  if type(messages) ~= "table" then return messages, { pruned = 0, saved = 0 } end

  local limit = tonumber(opts.limit) or DEFAULT_PRUNE_CHARS
  local head_chars = tonumber(opts.head_chars) or 4000
  local tail_chars = tonumber(opts.tail_chars) or 1000
  -- 只留一条尾巴的余量：头尾加起来不能超过上限，否则"剪"完反而更长。
  head_chars = math.min(head_chars, limit - tail_chars)
  if head_chars < 0 then head_chars = 0 end

  local out, pruned, saved = {}, 0, 0
  for index, msg in ipairs(messages) do
    local body = type(msg) == "table" and msg.role == "tool" and text_of(msg.content) or nil
    if body and #body > limit then
      local copy = {}
      for key, value in pairs(msg) do copy[key] = value end
      local shorter = clip(body, head_chars, tail_chars)
      copy.content = shorter
      -- 标记一下：这一条被剪过。下一次压缩不必再剪它，人和程序都能看出来。
      copy.pruned = true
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
