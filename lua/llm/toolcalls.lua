-- 流式工具调用分片 → 一次完整调用。
--
-- 厂商把一次调用拆成若干片发出来：第一片带 id 和名字，后面的片只带
-- `arguments` 的下一截。拼回去必须按 `index` 分组，因为并行调用会交错。
--
-- `acc` 是不透明的：调用方只负责 `{}` 建表再一路传进来，里面放什么由本模块决定。

local M = {}

-- `_tc` 而不是 `calls`：不进 `pairs(acc)` 的视线，也不会和调用方自己的字段撞名。
local function state(acc)
  if type(acc) ~= "table" then
    error("llm.toolcalls: acc 必须是表", 3)
  end
  local st = acc._tc
  if not st then
    st = { map = {}, last = 0 }
    acc._tc = st
  end
  return st
end

-- 有网关省掉 `index`（只发一次调用时最常见），退回上一次用过的下标：
-- 一律当 0 处理会把并行调用并成一条。
local function index_of(st, delta)
  local index = delta.index
  if index == nil then
    index = st.last
  end
  if type(index) ~= "number" or index ~= math.floor(index) or index < 0 then
    error(("llm.toolcalls.push: 非法 index %s（%s）"):format(tostring(delta.index), type(delta.index)), 3)
  end
  st.last = index
  return index
end

local function entry_for(st, index)
  local entry = st.map[index]
  if not entry then
    entry = { index = index, names = {}, arguments = {} }
    st.map[index] = entry
  end
  return entry
end

-- 分片按数组存、结束时才 concat：逐片拼接是 O(n²)，一段长参数能明显拖慢。
local function append(parts, value, what)
  if value == nil then
    return
  end
  if type(value) ~= "string" then
    error(("llm.toolcalls: %s 必须是字符串，收到 %s"):format(what, type(value)), 3)
  end
  parts[#parts + 1] = value
end

--- 累积一片。
function M.push(acc, delta)
  local st = state(acc)
  if type(delta) ~= "table" then
    error("llm.toolcalls.push: delta 必须是表", 2)
  end

  local entry = entry_for(st, index_of(st, delta))
  -- 只认第一片的 id：后续片偶尔带自己的 id，覆盖会让调用方对不上 tool_result。
  if entry.id == nil and delta.id ~= nil then
    entry.id = delta.id
  end

  local fn = delta["function"]
  if fn ~= nil and type(fn) ~= "table" then
    error("llm.toolcalls.push: delta.function 必须是表", 2)
  end
  if fn then
    -- 名字也拼：Anthropic 系网关会把函数名拆成几段发。
    append(entry.names, fn.name, "function.name")
    append(entry.arguments, fn.arguments, "function.arguments")
  end
end

--- -> { {id, name, arguments}, ... }，按 index 升序。
---
--- 不写回也不清空 `acc`：调用方可能在一次响应里反复读（日志、事件流各一次）。
function M.finish(acc)
  local st = state(acc)

  local ordered = {}
  for _, entry in pairs(st.map) do
    ordered[#ordered + 1] = entry
  end
  table.sort(ordered, function(a, b) return a.index < b.index end)

  local calls = {}
  for i, entry in ipairs(ordered) do
    local arguments = table.concat(entry.arguments)
    calls[i] = {
      id = entry.id,
      name = #entry.names > 0 and table.concat(entry.names) or nil,
      -- 空串不是合法 JSON，而调用方拿到 arguments 的第一件事就是解析它。
      arguments = arguments ~= "" and arguments or "{}",
    }
  end
  return calls
end

return M
