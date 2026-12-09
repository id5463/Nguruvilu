-- 回合续跑：把"这一回合到此为止，但会话不要停"表达成一个返回值。
--
-- # 为什么这里什么都不做
--
-- 续跑的时机是"消息全部落盘之后"，而落盘属于拥有回合的那一方（它手里才有
-- session 和这批消息）。在 renew 里再跑一回合，等于在一个可能还没写完的历史上
-- 叠下一层；而在这里新起一个进程（`agent.spawn`）会丢掉刚装上的工具表——那正是
-- 要续跑的唯一原因。所以本模块只回答"这一回合结束后请立刻再开一回合"，并原样
-- 带着理由，由调用方在自己的收尾点上动手。
--
-- 也不留进程内的"待续"标记：标记要跨模块传递就得有一处共享状态，而共享状态意味
-- 着一处误调可以让**别的**会话、别的回合被重开。返回值沿着调用链回去，就不存在
-- 这个可能。

local M = {}

local function reason_of(opts)
  -- 契约 5.7 的签名是 `agent.renew(reason)`，任务书写的是 `agent.renew { reason }`；
  -- 两种都收，因为只认一种会让另一种写法的调用方在校验处收到一个和它代码无关的错。
  local reason = type(opts) == "table" and opts.reason or opts
  if type(reason) ~= "string" then
    error(("agent.renew: 需要 reason（为什么这一回合要重开），收到 %s"):format(type(reason)), 3)
  end
  reason = reason:match("^%s*(.-)%s*$")
  -- 空理由不是"没说"而是"没法查"：一回合莫名其妙重开时，能看的只有这句话。
  if reason == "" then
    error("agent.renew: reason 是空的，下一回合没人知道为什么重开", 3)
  end
  return reason
end

--- 要求本回合正常收尾后立刻在同一会话上起下一回合。
---
--- 返回的标记只说明"还有下一回合"，不说明已经续了：真正的收尾在调用方那里。
function M.renew(opts)
  return { renewed = true, reason = reason_of(opts) }
end

return M
