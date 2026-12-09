-- 一轮对话的门面：循环、续跑、起子代理三件事在一起。
--
-- # 为什么要有这一层
--
-- `agent.loop` 是"怎么跑一轮"，`agent.renew` 是"跑完立刻再来一轮"，
-- `agent.spawn` 是"怎么起一个干净的自己"。调用方只该问"跑一轮"，
-- 而不是分别记住三个模块名——所以这里合成一张表。
--
-- 三者放在同一张表上还有一层意思：它们是同一件事的三个方向。
-- 换掉循环的包，换的应该是这一整张表，而不是只换其中一个。

local M = {}

local function mod(name)
  local module = package.loaded[name]
  if module == nil then
    local ok, loaded = pcall(require, name)
    if not ok then
      return nil, loaded
    end
    module = loaded
  end
  return module
end

--- 跑一轮。缺 `agent.loop` 是硬错误：没有它就没有内核。
function M.run(args)
  local loop, err = mod("agent.loop")
  if loop == nil then
    error(("agent: 加载 agent.loop 失败：%s"):format(tostring(err)), 0)
  end
  return loop.run(args)
end

--- 让调用方立刻在同一会话上再跑一轮。
---
--- 回合已经正常收尾（消息全部落盘），这里只返回一个标记；
--- 起下一轮是调用方的事，因为只有它知道会话在哪。
function M.renew(args)
  local renew = mod("agent.renew")
  if renew == nil then
    return { renewed = false, reason = "agent.renew 未加载" }
  end
  return renew.renew(args)
end

--- 怎么起一个干净的一次性 agent。**不启动**，只回答命令。
function M.spawn(args)
  local spawn = mod("agent.spawn")
  if spawn == nil then
    return nil, "agent.spawn 未加载"
  end
  return spawn.spawn(args)
end

return M
