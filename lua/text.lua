-- UTF-8 安全的截断工具。
--
-- # 为什么必须有这一层
--
-- Lua 字符串按字节索引，而中文在 UTF-8 里是 3 字节。`text:sub(1, 300)` 很
-- 容易切在某个字中间 —— 切出来的是一个**非法 UTF-8 字符串**。它在 Lua 里
-- 看起来只是普通的串，但一到 Rust 那边的 `host.json_encode` 就会抛：
--
--   deserialize error: invalid type: byte array, expected any valid JSON value
--
-- 这不是小概率：真实事故里 delegate 用 clip(task, 300) 记任务摘要，长中文
-- 任务每次都切在字中间 → 子代理明明已经起来了，工具却抛错、index 也没写成
-- （"派了但列表里看不到、还报错"）。同样的字节切片还出现在 delegate_check
-- 的日志尾、jobs 自动回传的 note、delegate_models / job_list / history 的
-- 命令与 arguments 显示里。所以所有"给人/给模型看之前截一下"的地方都走这里。
--
-- 约定：所有 limit 都是**字节数上限**，返回的串保证是合法 UTF-8，且不超过
-- 给定的字节数（`clip` 末尾会多一个省略号，不计入 limit，和其它模块一致）。

local M = {}

local function continuation(byte)
  return byte ~= nil and byte >= 0x80 and byte < 0xC0
end

--- <= at 的最大字符边界（0..#text）。at 落在连续字节中间时往回退到该字起点。
function M.cut(value, at)
  value = tostring(value or "")
  at = math.min(math.max(tonumber(at) or 0, 0), #value)
  while at > 0 and at < #value and continuation(value:byte(at + 1)) do
    at = at - 1
  end
  return at
end

--- 开头最多 limit 字节，不切半个字。
function M.head(value, limit)
  value = tostring(value or "")
  if limit == nil or #value <= limit then return value end
  return value:sub(1, M.cut(value, limit))
end

--- 末尾最多 limit 字节，不切半个字。
function M.tail(value, limit)
  value = tostring(value or "")
  if limit == nil or #value <= limit then return value end
  local start = math.max(0, #value - limit)
  -- 起点落在某个字中间时往前挪到下一个字边界（往后挪保证长度 ≤ limit）。
  while start < #value and continuation(value:byte(start + 1)) do
    start = start + 1
  end
  return value:sub(start + 1)
end

--- 最多 limit 字节 + 省略号；没超就原样返回。
function M.clip(value, limit, ellipsis)
  value = tostring(value or "")
  if limit == nil or #value <= limit then return value end
  return M.head(value, limit) .. (ellipsis or "…")
end

return M
