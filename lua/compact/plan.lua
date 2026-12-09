-- 压缩的判定与切分：什么时候该压、压到哪里为止。
--
-- 这里只做决定，不动消息：摘要与替换在 `compact.summary` / `compact.apply`。
-- 分开是为了让判定可以在发请求之前的每一步反复问一次，且问多少次都没有副作用。

local M = {}

-- 窗口用到这个比例就该压了。这个数以前是常数 75，即使 settings 里写着
-- compact_percent 也读不到 —— 于是"能不能改"这个问题的答案永远是"不能"。
-- 现在它是默认值：`should` 的第三个参数优先，没有才用它。
local DEFAULT_PERCENT = 75

-- 一段少于两条的消息不值得压：一次摘要调用的钱，换回来的是比这两条更少的字。
local MIN_SUMMARIZE = 2

--- 现在该压缩了吗。
---
--- 数字不全会话返回 false：没有可信的窗口就不该改写历史，猜出来的阈值只会
--- 让"为什么压了/为什么没压"变成事后查不出来的问题。
---
--- `percent` 是 compact_percent，可以是数字也可以是返回数字的函数；两种都收，
--- 因为装配点手里可能是 settings 表，也可能是一个查询函数。
function M.should(tokens, window, percent)
  if type(tokens) ~= "number" or type(window) ~= "number" then
    return false
  end
  if tokens <= 0 or window <= 0 then
    return false
  end
  local share = type(percent) == "function" and percent() or percent
  share = tonumber(share)
  -- 越界的阈值没有意义：100 以上永远不压，0 以下每步都压。夹到 1..100。
  if share == nil then
    share = DEFAULT_PERCENT
  else
    share = math.max(1, math.min(100, share))
  end
  return tokens >= window * share / 100
end

--- 切在哪：前面多少条压成摘要，后面多少条原样留着。
---
--- `keep` 是目标不是承诺。切点会往前挪，因为一段以 `role="tool"` 开头的历史在
--- 请求体里是非法的——工具结果只允许紧跟发起它的那条 assistant，切开就是 400。
function M.plan(messages, keep)
  if type(messages) ~= "table" then
    return nil
  end
  local total = #messages
  -- 至少留一条：用户刚说的那句必须原样到达模型。
  local target = math.max(1, math.floor(tonumber(keep) or 1))
  if total <= target then
    return nil
  end

  local first = total - target + 1
  while first > 1 and type(messages[first]) == "table"
    and messages[first].role == "tool" do
    first = first - 1
  end

  local summarize = first - 1
  if summarize < MIN_SUMMARIZE then
    return nil
  end
  return { summarize = summarize, keep = total - summarize }
end

return M
