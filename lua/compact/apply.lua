-- 把压缩计划落到历史：被压掉的那段换成一条摘要消息。
--
-- # 输出的三层
--
--      [pinned]  …… 被保护的消息，原样，按原顺序
--      [summary] …… 一条，带版本号
--      [recent]  …… 保留下标之后的原文
--
-- 上一版只有后两层，于是第一条 user（用户的原始要求）可能被压进摘要里，后面
-- 只能指望摘要记得住。pinned 层把"绝对不能丢"的东西从摘要里解出来。
--
-- # 摘要由 `user` 承载
--
-- `assistant` 一旦带 tool_calls 就必须紧跟它的结果，而摘要是凭空多出来的一条，
-- 没有结果可跟；`system` 会被装配点当成注入片段另算。
--
-- # 为什么摘要消息要带版本号
--
-- 下一轮压缩要能认出"这是一份已有的交接单"而不是一段普通历史 —— 认出来了才能
-- 做增量更新（在旧摘要上补，而不是把旧摘要再摘要一遍）。版本号是那个判据，
-- 也是事后回答"这段历史被压过几次"的唯一线索。

local M = {}

-- 和旧版逐字相同：磁盘上已有的会话、以及按前缀认摘要的导出，都靠这一串。
local MARKER = "[summary of earlier conversation]"

-- 没有这段框，摘要会被续跑的模型当成"用户刚说的话"，然后被反驳或复述一遍。
--
-- 最后半句 `without acknowledging this checkpoint` 是最容易漏、也最值钱的一句：
-- 少了它，下一个模型会先回一句"好的，我看到了之前的摘要"，白烧一次回复。
-- 措辞照抄 DSH（compaction-basic/src/summarizer.ts:69-70）。
local HANDOFF = "This is an automatically generated checkpoint condensing an earlier "
  .. "span of the conversation to free up context. Treat the captured context as "
  .. "established background and build on it without restating it. Continue the task "
  .. "directly from the messages that follow, without acknowledging this checkpoint.";

-- 摘要正文的包裹标签。有了它，`previous()` 就能按标签取正文，不用靠"找到那段
-- 框架文字之后剩下的都是正文"这种脆弱规则。
local OPEN_TAG = "<compacted-summary>"
local CLOSE_TAG = "</compacted-summary>"

-- 用标签把正文包起来，顺手把模型自己加的围栏或重复标签去掉。
local function framed(body)
  local text = body:gsub("^%s*<compacted%-summary>%s*", ""):gsub("%s*</compacted%-summary>%s*$", "")
  return OPEN_TAG .. "\n" .. text .. "\n" .. CLOSE_TAG
end

M.MARKER = MARKER
M.HANDOFF = HANDOFF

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
--- 造一条摘要消息。导出给 `compact.record` 用：加载时重放要把摘要拼回历史。
function M.summary_message(body, version)
  local head = version and ("%s v%d"):format(MARKER, version) or MARKER
  return {
    role = "user",
    content = head .. "\n" .. HANDOFF .. "\n" .. framed(body),
    -- 不 pin：摘要下一轮会被**合并进新的一份**，留着它原样会让历史里同时存在
    -- 新旧两份交接单，内容重叠、还占 token。认出靠 MARKER 前缀，不靠这个字段。
  }
end

--- 认出历史里已有的摘要。-> 版本号, 正文；不是摘要就返回 nil。
---
--- 兼容没有版本号的老摘要（第一次压缩写的就是那种）：当成 v1。
function M.previous(content)
  if type(content) ~= "string" then return nil end
  -- 带标签的一律按标签取正文（新格式）。
  local opening = content:find(OPEN_TAG, 1, true)
  if opening then
    local from = opening + #OPEN_TAG
    local closing = content:find(CLOSE_TAG, from, true)
    local body = closing and content:sub(from, closing - 1) or content:sub(from)
    body = body:gsub("^%s+", ""):gsub("%s+$", "")
    if body == "" then return nil end
    local version = tonumber(content:match("v(%d+)")) or 1
    return version, body
  end
  local version, rest = content:match("^" .. MARKER:gsub("[%[%]]", "%%%0") .. " v(%d+)\n(.*)$")
  if version then
    local handoff_end = rest:find("\n", (rest:find(HANDOFF, 1, true) or 0) + #HANDOFF)
    return tonumber(version), (handoff_end and rest:sub(handoff_end + 1) or rest)
  end
  if content:sub(1, #MARKER) == MARKER then
    local at = content:find(HANDOFF, 1, true)
    return 1, (at and content:sub(at + #HANDOFF + 1) or content)
  end
  return nil
end

function M.apply(messages, plan, summary, opts)
  if type(messages) ~= "table" then
    fail(("messages 必须是数组，收到 %s"):format(type(messages)))
  end
  local body = body_of(summary)
  local n = split_of(messages, plan)
  check_boundary(messages, n)
  opts = type(opts) == "table" and opts or {}

  local out = {}
  -- 1) pinned：被保护的消息原样按原顺序放在最前面。
  for _, index in ipairs(plan.pinned or {}) do
    local msg = messages[index]
    if type(msg) == "table" then
      local copy = {}
      for key, value in pairs(msg) do copy[key] = value end
      copy.pin = nil
      out[#out + 1] = copy
    end
  end
  -- 2) 摘要。
  out[#out + 1] = M.summary_message(body, opts.version)
  -- 3) 保留段。
  for index = n + 1, #messages do
    out[#out + 1] = messages[index]
  end
  return out
end

return M
