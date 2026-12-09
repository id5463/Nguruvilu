-- 把压缩计划落到历史：被压掉的那段换成一条摘要消息。
--
-- 摘要由 `user` 承载：`assistant` 一旦带 tool_calls 就必须紧跟它的结果，而摘要是
-- 凭空多出来的一条，没有结果可跟；`system` 会被装配点当成注入片段另算。

local M = {}

-- 和旧版逐字相同：磁盘上已有的会话、以及按前缀认摘要的导出，都靠这一串。
local MARKER = "[summary of earlier conversation]"

-- 没有这段框，摘要会被续跑的模型当成"用户刚说的话"，然后被反驳或复述一遍。
local HANDOFF = "Another language model started to solve this problem and produced a "
  .. "summary of its thinking process. You also have access to the state of the tools "
  .. "that were used by that language model. Use this to build on the work that has "
  .. "already been done and avoid duplicating work. Here is the summary produced by "
  .. "the other language model, use the information in this summary to assist with "
  .. "your own analysis:"

M.MARKER = MARKER

local function fail(why)
  error(("compact.apply: %s"):format(why), 0)
end

local function body_of(summary)
  if type(summary) ~= "string" or summary:match("^%s*$") then
    fail("summary 是空的：一条没有内容的摘要只是假装存在的记忆")
  end
  return summary
end

-- `keep` 与 `summarize` 互相能推出来，缺哪个都认：plan 的提供方可能只给其中一个。
local function split_of(messages, plan)
  if type(plan) ~= "table" then
    fail(("plan 必须是 compact.plan 给的表，收到 %s"):format(type(plan)))
  end
  local n = tonumber(plan.summarize)
  if n == nil then
    local keep = tonumber(plan.keep)
    if keep == nil then
      fail("plan 里既没有 summarize 也没有 keep")
    end
    n = #messages - keep
  end
  if n % 1 ~= 0 then
    fail(("切点是 %s 条消息，不是整数"):format(tostring(n)))
  end
  if n < 1 then
    fail("没有可以压的消息")
  elseif n > #messages then
    fail(("plan 要压 %d 条，历史只有 %d 条"):format(n, #messages))
  end
  return n
end

-- 保留段若以 `tool` 开头，它的调用被压进了摘要里，端点会回 400。
local function check_boundary(messages, n)
  local first = messages[n + 1]
  if type(first) == "table" and first.role == "tool" then
    fail(("切点 %d 落在 tool 结果上，那条结果的前置调用会被压掉"):format(n))
  end
end

-- 这里不造 id：id 的序号计数器在 message.lua 的闭包里，这边另开一个会从 1 重新数，
-- 两条不同的消息就撞成同一个 id。缺 id 的表由 message.id() 现算并写回。
local function summary_message(body)
  return {
    role = "user",
    content = MARKER .. "\n" .. HANDOFF .. "\n" .. body,
  }
end

function M.apply(messages, plan, summary)
  if type(messages) ~= "table" then
    fail(("messages 必须是数组，收到 %s"):format(type(messages)))
  end
  local body = body_of(summary)
  local n = split_of(messages, plan)
  check_boundary(messages, n)

  local out = { summary_message(body) }
  for i = n + 1, #messages do
    out[#out + 1] = messages[i]
  end
  return out
end

return M
