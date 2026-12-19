-- 压缩的**策略**：一条流水线，一个入口。
--
-- # 为什么要有这一层
--
-- 零件（切分 / 摘要 / 应用）早就是可以换的：`loop` 从 `package.loaded` 按名字取
-- 它们。但"先做什么、后做什么、做几级"是写死在循环里的，包只能换零件、不能换
-- 流程。于是"先给大输出换成落盘指针再摘要""两级摘要""不摘要改成检索回填"这类
-- 改动全都得动内核源码 —— 而它们恰恰是压缩最容易出效果的地方。
--
-- 现在流程也在一张表上：
--
--   * 包把 `package.loaded["compact.strategy"]` 换成自己那张表 → 整条策略换掉
--   * 或者只注册一个 `dispatch` 的 `"compact"` 钩子 → 它先说话，返回 nil 才走默认
--
-- # 为什么换策略必须是显式的
--
-- 同一段历史用两种策略压出来是不同的结果，而历史改写**不可逆**。所以"谁赢了"
-- 必须是用户或包明确声明的，不能取决于加载顺序 —— 那会让"为什么这段历史变成
-- 这样"在事后完全查不出来。

local M = {}

local function dep(name)
  return package.loaded[name]
end

local function need(name)
  local module = dep(name)
  if type(module) ~= "table" then
    return nil, ("压缩缺零件：%s 没加载"):format(name)
  end
  return module
end

--- 走一遍默认策略：判定 → 切分 → 摘要 → 应用。
---
--- 返回 `new_messages, report`，或者 `nil, 原因`（原因给事件看，不抛错 ——
--- 压不动不是错误，历史原样是最好的退路）。
---
--- `opts` 需要：`messages`、`tokens`、`window`、`percent`、`keep_tokens`、
--- `model`、`client`（一次摘要请求怎么发）。
function M.compact(opts)
  if type(opts) ~= "table" then return nil, "strategy.compact 需要一张表" end
  local messages = opts.messages
  if type(messages) ~= "table" or #messages == 0 then return nil, "没有消息" end

  local plan, bad = need("compact.plan")
  if not plan then return nil, bad end
  local summary, bad2 = need("compact.summary")
  if not summary then return nil, bad2 end
  local apply, bad3 = need("compact.apply")
  if not apply then return nil, bad3 end
  local estimate = dep("compact.estimate")

  -- 第一步：该不该压。不带理由的 false 等于"为什么没压"无从查起。
  local needed, why = plan.should(opts.tokens, opts.window, opts.percent)
  if not needed then
    return nil, why or "不该压"
  end

  -- 第二步：切在哪。
  -- 保留预算：显式设置优先；没给就按窗口的 35% 算。
  --
  -- 以前这里直接把 nil 透传给 plan，而 plan 的默认是写死的 12000 token —— 和窗口
  -- 无关。于是在小窗口上（6000）实测：总量 5292、远超门槛，plan 却说"要压的只有
  -- 0 条"，因为保留预算比总量还大。35% 正是梯子第一层的门槛（以下不动手），
  -- 所以"留下 35%"和"压力不大就什么都不做"本来就该是同一个数。
  local keep = tonumber(opts.keep_tokens)
  if not keep or keep < 1 then
    local window = tonumber(opts.window)
    keep = (window and window > 0) and math.max(1024, math.floor(window * 0.35)) or nil
  end

  local cut, cut_why = plan.plan(messages, {
    keep_tokens = keep,
    count = estimate and estimate.each(messages) or nil,
  })
  if not cut then return nil, cut_why or "没有可压的段" end

  -- 旧摘要在被压段里 —— 它可能已经被 pinned 层挤到第 2、第 3 位，所以不能
  -- 只看 messages[1]。找出来单独交给摘要器当"上一份交接单"，并从转写里排除：
  -- 让它以普通历史出现，模型就会把它当叙述重写一遍，又退回"摘要套摘要"。
  local previous, version
  local face = package.loaded["compact.apply"]
  if type(face) == "table" and type(face.previous) == "function" then
    for index = 1, cut.summarize do
      local msg = messages[index]
      if type(msg) == "table" and msg.role == "user" then
        local found, body = face.previous(msg.content)
        if found then
          previous, version = body, found
          break
        end
      end
    end
  end

  local head = {}
  for index = 1, cut.summarize do
    local msg = messages[index]
    local skip = false
    if previous and type(msg) == "table" and msg.role == "user" then
      local found = face.previous(msg.content)
      skip = found ~= nil
    end
    if not skip then head[#head + 1] = msg end
  end

  -- 第三步：摘要。拿不到可用摘要就整条放弃，历史原样留着。
  local ok, body = pcall(summary.summary, {
    messages = head,
    model = opts.model,
    client = opts.client,
    -- 上一版的摘要：有它，摘要器要做的是"更新"而不是"重写"，
    -- 这是避免"摘要套摘要"逐层退化的关键。
    previous = previous or opts.previous,
    version = (version or opts.version or 0) + 1,
    chunk_tokens = opts.chunk_tokens,
    message_chars = opts.message_chars,
  })
  if not ok then return nil, ("摘要失败：%s"):format(tostring(body)) end

  -- 第四步：落到历史里。
  local next_version = (version or opts.version or 0) + 1
  local ok_apply, out = pcall(apply.apply, messages, cut, body, { version = next_version })
  if not ok_apply then return nil, ("应用失败：%s"):format(tostring(out)) end

  -- 收缩门：摘要必须真的比它替代的东西小。
  --
  -- 没有这道门，"压缩"可能把历史压得更大 —— 而它一旦落进视图，下一次就会
  -- 以更大的基数再压一次，几轮之后窗口反而更紧。DSH 也有这一条。
  if estimate then
    local after = estimate.total(out)
    local before = opts.tokens or 0
    if before > 0 and after >= before then
      return nil, ("摘要没有变小（%d → %d token），拒绝应用"):format(before, after)
    end
  end

  return out, {
    -- `plan` 和 `summary` 给落盘用：压缩记录要描述"被替换的那一段"
    -- （切点、pinned 下标）以及摘要正文本身。
    plan = cut,
    summary = body,
    version = next_version,
    summarized = cut.summarize,
    pinned = #(cut.pinned or {}),
    kept = #out - 1 - #(cut.pinned or {}),
    tokens_before = opts.tokens,
    tokens_after = estimate and estimate.total(out) or nil,
    summarized_tokens = cut.summarized_tokens,
    kept_tokens = cut.kept_tokens,
  }
end

--- 走一遍"谁能压"：先问 `dispatch` 的 `compact` 钩子，没有就走默认策略。
---
--- 钩子返回 `new_messages`（表）表示它包了；返回 nil 表示"我不接，走默认"。
--- 抛错一律当成没接住：一个坏掉的包不该让整回合开不了口。
function M.run(opts)
  local dispatch = dep("dispatch")
  if type(dispatch) == "table" and type(dispatch.has) == "function"
    and dispatch.has("compact") and type(dispatch.call) == "function" then
    local ok, out, report = pcall(dispatch.call, "compact", opts)
    if ok and type(out) == "table" and type(out[1]) == "table" then
      return out, type(report) == "table" and report or { by = "dispatch" }
    end
  end
  return M.compact(opts)
end

return M
