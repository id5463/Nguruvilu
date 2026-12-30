-- 从 DSH 移植的两件核心计算（不带 DSH 的 Cordis 服务/投影层）：
--
--   1) M.spec(opts)   —— @deepseek-ai/dsh-compaction-basic/src/config.ts 的压缩预算：
--        messageBudget = window - reserve（reserve = 本次请求预留的输出 token）
--        threshold     = min(floor(window × thresholdRatio), messageBudget - headroom)
--        retain        = messageBudget × retainRatio（或显式 retainTokens）
--        （thresholdRatio 默认 0.8、headroomTokens 默认 65536、retainRatio 默认 0.16）
--        这里把这些值从 settings 读：compact_percent/100 当 thresholdRatio，
--        compact_headroom_tokens、compact_retain_ratio、compact_keep_tokens（显式保留）。
--        校验 retain < threshold（DSH 如此；夹到 threshold×0.9）。
--
--   2) M.tokens(messages, estimate, usage, anchor) —— @deepseek-ai/dsh-token-meter（MIT）
--      的 usage 基线 + 尾随增量（也就是 Pi 的 estimateContextTokens 口径）：
--        有真实 usage 且锚点合法（anchor = 发那次请求时 messages 的条数）时：
--          tokens = usage + Σ estimate.message(messages[anchor+1 ..])   （只估之后新增的）
--        否则退回 estimate.total(messages)。
--
-- 许可证：DSH 的 token-meter 是 MIT（deepseek-ai/deepseek-harness）；这里的数值/公式
-- 与上面两个上游文件对应。文本估算在 compact/estimate.lua（ASCII ÷4、中文 1 字 1 token）。

local M = {}

local function setting(key, fallback)
  local store = package.loaded["settings"]
  if type(store) == "table" and type(store.read) == "function" then
    local ok, value = pcall(store.read, key)
    if ok and value ~= nil then return value end
  end
  return fallback
end

local DEFAULT_THRESHOLD_RATIO = 0.8
local DEFAULT_HEADROOM_TOKENS = 65536
local DEFAULT_RETAIN_RATIO = 0.16

--- 计算压缩预算（DSH ResolvedCompactSpec 简化版）。
--- opts:
---   window        上下文窗口 token（必填）
---   reserve       输出预留；缺省用 settings.max_output_tokens，夹到 window/2
---   ratio         压力阈值/窗口；缺省 compact_percent/100，再缺省 0.8
---   headroom      额外余量；缺省 settings.compact_headroom_tokens，再缺省 65536
---   retain_tokens 显式最近保留；缺省 settings.compact_keep_tokens（>0 时）否则按比例
---   retain_ratio  缺省 settings.compact_retain_ratio，再缺省 0.16
--- 返回 { window, reserve, message_budget, ratio, headroom, threshold, retain, usable, percent }
---   usable  = messageBudget（供 fallback 的硬上限）
---   percent = threshold / window（给 compact.strategy 的 plan.should 用，两层同一条线）
function M.spec(opts)
  opts = type(opts) == "table" and opts or {}
  local window = tonumber(opts.window) or 0
  local reserve = tonumber(opts.reserve)
  if reserve == nil then reserve = tonumber(setting("max_output_tokens", 0)) or 0 end
  if reserve < 0 then reserve = 0 end
  if window > 0 then
    local half = math.floor(window / 2)
    if reserve > half then reserve = half end
  end

  local ratio = tonumber(opts.ratio)
  if ratio == nil then
    local pct = tonumber(setting("compact_percent", nil))
    if pct ~= nil then ratio = pct / 100 end
  end
  if ratio == nil or ratio <= 0 or ratio > 1 then ratio = DEFAULT_THRESHOLD_RATIO end

  local headroom = tonumber(opts.headroom)
  if headroom == nil then
    headroom = tonumber(setting("compact_headroom_tokens", DEFAULT_HEADROOM_TOKENS))
      or DEFAULT_HEADROOM_TOKENS
  end
  if headroom < 0 then headroom = 0 end

  local budget = window - reserve
  local threshold = math.min(math.floor(window * ratio), budget - headroom)
  if threshold < 1024 then
    -- 小窗口/预留过大：DSH 这时会校验失败；这里退化到 window × ratio 并夹进预算。
    threshold = math.floor(window * ratio)
    if budget > 0 and threshold > budget then threshold = budget end
  end
  if threshold < 1 then threshold = 1 end

  local retain = tonumber(opts.retain_tokens)
  if retain == nil then
    local configured = tonumber(setting("compact_keep_tokens", 0))
    if configured and configured > 0 then retain = configured end
  end
  if retain == nil or retain <= 0 then
    local rr = tonumber(opts.retain_ratio)
    if rr == nil then rr = tonumber(setting("compact_retain_ratio", DEFAULT_RETAIN_RATIO)) end
    if rr == nil or rr <= 0 or rr >= 1 then rr = DEFAULT_RETAIN_RATIO end
    retain = math.floor(budget * rr)
  end
  if retain < 1024 then retain = math.min(1024, math.max(0, budget)) end
  if retain >= threshold then retain = math.max(0, math.floor(threshold * 0.9)) end

  local usable = budget
  if usable < 1024 then usable = window end
  if usable < 1 then usable = 1 end

  return {
    window = window,
    reserve = reserve,
    message_budget = budget,
    ratio = ratio,
    headroom = headroom,
    threshold = threshold,
    retain = retain,
    usable = usable,
    percent = (window > 0) and (threshold / window) or ratio,
  }
end

--- 当前上下文 token：usage 锚点 + 锚点之后消息的估算增量。
function M.tokens(messages, estimate, measured_usage, measured_anchor)
  local count = type(messages) == "table" and #messages or 0
  local guess = 0
  if type(estimate) == "table" and type(estimate.total) == "function" then
    guess = tonumber(estimate.total(messages)) or 0
  end
  if type(measured_usage) == "number" and measured_usage > 0
    and type(measured_anchor) == "number" and measured_anchor >= 0
    and measured_anchor <= count then
    local trailing = 0
    if type(estimate) == "table" and type(estimate.message) == "function" then
      for index = measured_anchor + 1, count do
        trailing = trailing + (tonumber(estimate.message(messages[index])) or 0)
      end
    end
    return measured_usage + trailing
  end
  return guess
end

return M
