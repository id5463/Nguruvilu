-- 压缩的判定与切分：什么时候该压、压到哪里为止。
--
-- 这里只做决定，不动消息：摘要与替换在 `compact.summary` / `compact.apply`。
-- 分开是为了让判定可以在发请求之前的每一步反复问一次，且问多少次都没有副作用。
--
-- # 三处和上一版的根本区别
--
-- 1. **按 token 切，不按条数**。以前是"留最近 80 条"，于是一条 5 MB 的 bash 回显
--    和一条"好"字权重完全一样 —— 历史里只要有一坨大输出，80 条就够撑爆窗口，
--    而全是短消息时又压得太狠。
-- 2. **有 pinned 层**。用户的原始要求（第一条 user）、显式标记过的消息、以及最后
--    一条消息，永远不进摘要。以前它们可能被压掉，只能指望摘要记得住。
-- 3. **切点必须落在"一问一答"的接缝上**。tool 结果不能和它的调用分开（端点会
--    400），上一条 assistant 带了 tool_calls 时保留段也不能从它的结果中间开始。

local M = {}

-- 窗口用到这个比例就该压了。
local DEFAULT_PERCENT = 75

-- 保留段的目标大小（token）。这是"短文原样留着"的预算，不是条数。
-- 读一个设置；没有 settings 模块或读不到就用调用方给的默认值。
---
--- 这些阈值以前是模块里的常量。做成设置是因为它们全都"因机器而异"：
--- 模型换了 tokenizer 就变了、窗口大小不一样保留预算也不该一样。
local function setting(key, fallback)
  local store = package.loaded["settings"]
  if type(store) == "table" and type(store.read) == "function" then
    local ok, value = pcall(store.read, key)
    if ok and value ~= nil then return value end
  end
  return fallback
end
local DEFAULT_KEEP_TOKENS = 12000

-- 一段少于这么多条的消息不值得压：一次摘要调用的钱，换回来的是比这几条更少的字。
local MIN_SUMMARIZE = 3

--- 现在该压缩了吗。
---
--- 数字不全会话返回 false：没有可信的窗口就不该改写历史。**但要能解释为什么没压**
--- —— 所以第二个返回值是原因，给事件和日志用。以前只有一个布尔，于是"为什么一直
--- 没压"是一个查不出来的问题（真实踩过：settings 里 context_window 写着 1048576，
--- 而模型的真实窗口是 128k，结果是永远不压）。
---
--- 返回 `needed, reason, share`。
function M.should(tokens, window, percent)
  if type(tokens) ~= "number" or type(window) ~= "number" then
    return false, "没有可信的 token 数或窗口大小"
  end
  if tokens <= 0 then return false, "历史是空的" end
  if window <= 0 then return false, "窗口是 0" end

  local share = type(percent) == "function" and percent() or percent
  share = tonumber(share)
  if share == nil then
    share = DEFAULT_PERCENT
  else
    share = math.max(1, math.min(100, share))
  end

  local line = window * share / 100
  local reason = ("占了 %d/%d（阈值 %d）"):format(tokens, window, math.floor(line))
  return tokens >= line, reason, share
end

--- 这条消息能不能进摘要。
---
--- 两种留住：第一条 user（任务原话）与显式 `pin = true`。最后一条天然在保留段里，
--- 这里不用重复保护。
local function protected_at(msg, index)
  if type(msg) ~= "table" then return false end
  -- 摘要永远不进 pinned 层：它是"要被合并进下一份摘要"的输入。老会话里可能已经
  -- 存着带 pin 的摘要（早期版本这么写过），所以这里按前缀再拦一次。
  if type(msg.content) == "string" then
    local apply = package.loaded["compact.apply"]
    if type(apply) == "table" and type(apply.previous) == "function" then
      if apply.previous(msg.content) then return false end
    end
  end
  if msg.pin == true then return true end
  return index == 1 and msg.role == "user"
end

--- 切在哪：前面多少条压成摘要，后面多少条原样留着。
---
--- `opts.keep_tokens` 是目标不是承诺；给不够时保留段会更大。
--- 返回 `{ summarize, keep, pinned, summarized_tokens, kept_tokens, tokens }`，
--- 或者 `nil, 原因`。
---
--- `opts.count` 可以传进来一个"每条多少 token"的数组（`compact.estimate.each`），
--- 没有就现算。
function M.plan(messages, opts)
  if type(messages) ~= "table" then return nil, "messages 不是数组" end
  opts = type(opts) == "table" and opts or {}

  local total = #messages
  if total == 0 then return nil, "没有消息" end

  local count = opts.count
  if type(count) ~= "table" or #count ~= total then
    local estimate = package.loaded["compact.estimate"]
    if type(estimate) ~= "table" then return nil, "compact.estimate 没加载" end
    count = estimate.each(messages)
  end

  local keep_tokens = tonumber(opts.keep_tokens) or tonumber(setting("compact_keep_tokens", 0))
  if keep_tokens == 0 then keep_tokens = DEFAULT_KEEP_TOKENS end
  if keep_tokens < 1 then keep_tokens = 1 end

  -- 保留段从尾部往前收，收到预算为止。至少收最后一条：用户刚说的那句必须原样
  -- 到达模型，摘要永远不能替代它。
  local first = total
  local kept = count[first] or 0
  while first > 1 do
    local added = kept + (count[first - 1] or 0)
    if added > keep_tokens then break end
    first = first - 1
    kept = added
  end

  -- 接缝：保留段必须"自给自足" —— 里面每一条 tool 结果都能找到它的调用，
  -- 也没有哪条调用的结果落在被压的那段里。做法是从切点往后做一次配平 fold：
  -- 带 tool_calls 的 assistant 记 +n，tool 结果记 -1，全程不为负且最后归零才可切。
  --
  -- 上一版只往后看一格（"不能以 tool 开头"），于是多轮工具调用被切成两半时
  -- 端点会回 400 —— 而那种 400 看起来像模型的问题，不像切点的问题。
  local function balanced(from)
    local open = 0
    for index = from, total do
      local msg = messages[index]
      if type(msg) == "table" then
        if msg.role == "tool" then
          open = open - 1
          if open < 0 then return false end
        elseif msg.role == "assistant" and type(msg.tool_calls) == "table" then
          open = open + #msg.tool_calls
        end
      end
    end
    -- 结尾还剩没闭合的调用不算我们的错：那是历史本身不完整（模型发了调用、
    -- 结果没回来就断了），切开它不会让请求变成 400。真正会把请求打成 400 的只有
    -- 一种情况 —— 保留段里出现一条 tool 结果、而它的调用被压进了摘要，也就是
    -- open 走到负数。所以这里**不要求最终归零**：
    --
    -- 要求归零会带来一个死循环：历史一旦不配平，"没有可用切点"就永远成立，
    -- 于是每一步都判定该压、又每一步都压不动（DSH 把这个 bug 编号成 CBR-001）。
    return true
  end

  local wanted = first
  while first > 1 and not balanced(first) do
    kept = kept + (count[first - 1] or 0)
    first = first - 1
  end
  -- 一个安全切点都没有时（历史本身就不配平：结果回来了、调用没了），
  -- 宁可切在预算想要的位置并**把这件事报出去**，也不要永远不压。
  -- "永远不压"是个死循环：每一步都判定该压、每一步都压不动（DSH 的 CBR-001）。
  --
  -- 但兜底本身也要落在**能应用**的切点上：预算想要的位置如果正好是一条 tool
  -- 结果（wanted=7 而 messages[7].role=="tool"），`compact.apply` 的 check_boundary
  -- 会拒绝整条计划 —— 摘要请求的钱已经花了、历史一条没动。实测的输入是
  -- [6 条 user][3 条孤立 tool 结果][最后一条 user]：unsafe 兜底给出 summarize=6，
  -- 边界落在 tool 上，apply 抛"切点 6 落在 tool 结果上"。
  --
  -- 所以兜底先在 wanted 之后（多压一点，保留段更小）找第一个不以 tool 结果开头的
  -- 位置；找到还不算安全切点的，只能留"最后一条"+pinned（summarize=total-1）。
  -- 再找不到就真的没有可用的切点，明说原因返回 nil —— 让上层走 fit 兜底，
  -- 而不是拿一个必然被拒的计划去换来一次白花的摘要调用。
  local unsafe = false
  if first <= 1 then
    unsafe = true
    -- 先找"又安全又能应用"的（balanced 且边界不是 tool 结果）；找不到再退一步只要求
    -- 能应用；都不行就真的压不动。
    local repaired, clean = nil, nil
    for index = wanted, total do
      local msg = messages[index]
      if not (type(msg) == "table" and msg.role == "tool") then
        repaired = repaired or index
        if balanced(index) then clean = index break end
      end
    end
    repaired = clean or repaired
    if not repaired then
      return nil, "历史不配平，且没有一个不以 tool 结果开头的切点（压不动）"
    end
    -- 多压了：把 kept 重算成"repaired 之后那几条"的和，报出去的数字才和实际保留段
    -- 对得上（保留段的 token 数被上层用来判断"压完是否变小"）。
    if repaired ~= wanted then
      kept = 0
      for index = repaired, total do kept = kept + (count[index] or 0) end
    end
    first = repaired
  end

  local summarize = first - 1
  if summarize < (tonumber(setting("compact_min_summarize", MIN_SUMMARIZE)) or MIN_SUMMARIZE) then
    return nil, ("要压的只有 %d 条，不值得压"):format(summarize)
  end

  -- 挑出落在摘要区间里、但必须原样留住的那些。
  local pinned, summarized_tokens = {}, 0
  for index = 1, summarize do
    if protected_at(messages[index], index) then
      pinned[#pinned + 1] = index
    else
      summarized_tokens = summarized_tokens + (count[index] or 0)
    end
  end

  -- 全是 pinned 等于没有可压的：别为 0 条消息花一次摘要调用。
  if summarized_tokens <= 0 then
    return nil, "要压的那段全是被保护的消息"
  end

  return {
    unsafe_cut = unsafe or nil,
    summarize = summarize,
    keep = total - summarize,
    pinned = pinned,
    summarized_tokens = summarized_tokens,
    kept_tokens = kept,
    tokens = count,
  }
end

return M
