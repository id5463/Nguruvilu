-- 注入预算：按优先级把 token 分给注入条目。
--
-- # 为什么估算要按字符类别加权
--
-- 统一的"四字符一个 token"是照拉丁文校准的。中日韩基本一字一 token，同一条
-- 规则会把预算少算三到四倍：读作窗口 25% 的预算实际上把窗口填满了，于是本该
-- 塞得下的注入被厂商拒掉，或者悄悄挤掉历史。所以按字符类别分档。

local M = {}

local EXHAUSTED = "预算用完"

local CJK = {
  { 0x3000, 0x303F }, { 0x3040, 0x30FF }, { 0x3400, 0x4DBF },
  { 0x4E00, 0x9FFF }, { 0xAC00, 0xD7AF }, { 0xF900, 0xFAFF },
  { 0xFF00, 0xFF60 }, { 0x20000, 0x3FFFF },
}

-- 用四分之一 token 的整数累计：0.25 / 0.5 / 1 token 三档都落成整数，没有浮点误差。
local function count_quarters(text)
  local quarters = 0
  for _, code in utf8.codes(text) do
    if code < 0x80 then
      quarters = quarters + 1
    else
      local one = false
      for _, block in ipairs(CJK) do
        if code >= block[1] and code <= block[2] then
          one = true
          break
        end
      end
      quarters = quarters + (one and 4 or 2)
    end
  end
  return quarters
end

--- 一段文本的粗略 token 数。
---
--- 空文本是 0：空条目该由调用方丢掉，在这里收 1 会让一堆空片段悄悄吃掉一条
--- 真注入的预算。
local function estimate(text)
  if type(text) ~= "string" or text == "" then
    return 0
  end
  local ok, quarters = pcall(count_quarters, text)
  -- 读坏的文件不是非法 UTF-8，也要能估算；这时退回四字符一 token。
  if not ok then
    quarters = #text
  end
  return (quarters + 3) // 4
end

--- 一条条目的花费：调用方手里有真数就用真数，否则从内容估。
local function cost_of(entry)
  local given = entry.tokens or entry.cost
  if type(given) == "number" and given >= 0 then
    return math.floor(given)
  end
  return estimate(entry.content or entry.text)
end

--- 按优先级分配 token。
---
--- 返回的每一项是 `{entry, granted}`，另带 `cost` 和 `reason`；`granted == 0`
--- 的那一条的 `reason` 说明是预算用完。第二个返回值是这次分配的汇总。
function M.allocate(entries, max_tokens)
  if type(entries) ~= "table" then
    error(("context.budget.allocate: entries 必须是表，收到 %s"):format(type(entries)), 2)
  end
  if type(max_tokens) ~= "number" or max_tokens % 1 ~= 0 or max_tokens < 0 then
    error(
      ("context.budget.allocate: max_tokens 必须是非负整数，收到 %s"):format(tostring(max_tokens)),
      2
    )
  end

  local rows = {}
  for index, entry in ipairs(entries) do
    if type(entry) ~= "table" then
      error(("context.budget.allocate: 第 %d 条不是表（%s）"):format(index, type(entry)), 2)
    end
    -- 两个字段都认：先写的条目用 `order`，新写法用 `priority`。
    local priority = entry.priority
    if priority == nil then
      priority = entry.order
    end
    if priority == nil then
      priority = 0
    end
    if type(priority) ~= "number" then
      error(
        ("context.budget.allocate: 第 %d 条的优先级不是数（%s）"):format(index, type(priority)),
        2
      )
    end
    rows[#rows + 1] = {
      entry = entry,
      priority = priority,
      cost = cost_of(entry),
      index = index,
    }
  end

  -- 同优先级按输入顺序：table.sort 不稳定，不给下标兜底的话同样的输入会给出
  -- 不同的上下文，缓存前缀和测试都会抖。
  table.sort(rows, function(a, b)
    if a.priority ~= b.priority then
      return a.priority > b.priority
    end
    return a.index < b.index
  end)

  local used, exhausted = 0, false
  local out = {}
  for _, row in ipairs(rows) do
    local granted, reason = 0, nil
    if exhausted then
      reason = EXHAUSTED
    elseif used + row.cost > max_tokens then
      -- 闸门，不是"跳过这一个大件"：跳过会让排在后面的小条目顶到前面去，
      -- 调用方看到的结果就和它自己给的优先级顺序矛盾了。
      exhausted, reason = true, EXHAUSTED
    else
      granted = row.cost
      used = used + granted
    end
    out[#out + 1] = { row.entry, granted, cost = row.cost, reason = reason }
  end

  return out, {
    used = used,
    budget = max_tokens,
    overflowed = exhausted,
    reason = exhausted and ("预算用完：%d/%d token"):format(used, max_tokens) or nil,
  }
end

return M
