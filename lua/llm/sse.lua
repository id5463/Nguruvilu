-- 流事件 → 内部事件。只认 OpenAI Chat Completions 的 `data: {...}` 形状。
--
-- 一帧可能同时带推理、正文、多个工具调用和用量，所以实现在 `all`（返回一帧的
-- 全部事件）；`sse` 是"一个事件"的入口，把剩下的放在第二个返回值里。

local M = {}

-- 各家写法不同，只读一个会静默丢掉整段推理：DeepSeek/Moonshot/智谱/llama.cpp
-- 用 `reasoning_content`，vLLM/Groq/Ollama 用 `reasoning`，OpenRouter 在上面
-- 再加一层 `reasoning_details` 数组。
local THINKING_KEYS = { "reasoning_content", "reasoning" }

local USAGE_PATHS = {
  input = { { "prompt_tokens" }, { "input_tokens" } },
  output = { { "completion_tokens" }, { "output_tokens" } },
  cached = {
    { "prompt_tokens_details", "cached_tokens" },
    { "input_tokens_details", "cached_tokens" },
    { "prompt_cache_hit_tokens" },
    { "cached_tokens" },
    { "cache_read_input_tokens" },
  },
  cache_created = { { "cache_creation_input_tokens" }, { "cache_creation_tokens" } },
  reasoning = {
    { "completion_tokens_details", "reasoning_tokens" },
    { "output_tokens_details", "reasoning_tokens" },
  },
}

local function trim(text)
  return text:match("^%s*(.-)%s*$")
end

local function at(source, path)
  local value = source
  for _, key in ipairs(path) do
    if type(value) ~= "table" then
      return nil
    end
    value = value[key]
  end
  return value
end

-- 计数可以是 JSON 整数，也可以是网关重新编码过的 `"123"` 或 `45.0`；`-1` 和
-- `4.5` 不是计数，读不出来就退 nil，凑一个整数会让"没人报"看起来像"报了 0"。
--
-- 返回值必须是**整数**：JSON 里的 `45.0` 在 Lua 里是浮点，`math.floor` 之后才是
-- 整数（这个内核的 Lua 有整数/浮点两套子类型）。带着 `20.0` 往外走会一路漏到
-- 事件和日志里（实测 `{"output":20.0}`），而下游用 `%d` 拼的地方会直接报错 ——
-- 也是"计数不该是小数"这条的本意。
local function count_of(value)
  if type(value) == "string" then
    value = tonumber(trim(value))
  end
  if type(value) == "number" and value >= 0 and value == math.floor(value) then
    return math.floor(value)
  end
end

-- 同一个字段有几种写法（`completion_tokens_details.reasoning_tokens` /
-- `output_tokens_details.reasoning_tokens`）时，只要有一条报了**正数**就用它。
--
-- 只取"第一个解得出整数"的那种会丢掉真值：实测一帧里两条都在、
-- `completion_tokens_details.reasoning_tokens = 0`（有的网关填 0 当"没算"），
-- 而 `output_tokens_details.reasoning_tokens = 5` —— 取第一个的结果是报 0，
-- 等于"没人报"和"报了 0"分不出来，而这条字段的意义正是要能分开。
-- 全都没有正数时才退到第一个解得出整数的（真有 0 就报 0）。
local function pick_count(usage, paths)
  local first
  for _, path in ipairs(paths) do
    local value = count_of(at(usage, path))
    if value then
      if value > 0 then return value end
      first = first or value
    end
  end
  return first
end

local function usage_event(usage)
  local out = { kind = "usage" }
  for field, paths in pairs(USAGE_PATHS) do
    local value = pick_count(usage, paths)
    if value then
      out[field] = value
    end
  end
  return out
end

-- `delta` 原样保留 wire 的嵌套 `["function"] = {name, arguments}`，它可以不转键
-- 直接喂 `llm.toolcalls.push`。
local function call_event(call)
  if type(call) ~= "table" then
    return nil
  end
  local delta = { index = call.index }
  if type(call.id) == "string" and call.id ~= "" then
    delta.id = call.id
  end
  local source = call["function"]
  if type(source) == "table" then
    local fn = {}
    if type(source.name) == "string" and source.name ~= "" then
      fn.name = source.name
    end
    if type(source.arguments) == "string" then
      fn.arguments = source.arguments
    end
    if next(fn) then
      delta["function"] = fn
    end
  end
  if delta.id == nil and delta["function"] == nil then
    return nil
  end
  return { kind = "tool_call", delta = delta }
end

local function push_text(out, kind, delta, key)
  local text = delta[key]
  if type(text) == "string" and text ~= "" then
    out[#out + 1] = { kind = kind, delta = text }
  end
end

local function thinking_events(out, delta)
  for _, key in ipairs(THINKING_KEYS) do
    push_text(out, "thinking", delta, key)
  end
  if type(delta.reasoning_details) ~= "table" then
    return
  end
  for _, part in ipairs(delta.reasoning_details) do
    if type(part) == "table" then
      push_text(out, "thinking", part, "text")
    end
  end
end

local function error_text(error_object)
  if type(error_object) == "table" then
    local message = error_object.message or error_object.error or error_object.type
    if message ~= nil then
      return tostring(message)
    end
  end
  if type(error_object) == "string" and error_object ~= "" then
    return error_object
  end
  return "提供商在流里报了一个错，但没说是什么"
end

local function frame_events(parsed)
  local out = {}
  local choices = parsed.choices
  local choice = type(choices) == "table" and choices[1] or nil
  if type(choice) ~= "table" then
    choice = nil
  end

  local delta = choice and choice.delta
  if type(delta) == "table" then
    thinking_events(out, delta)
    push_text(out, "text", delta, "content")
    if type(delta.tool_calls) == "table" then
      for _, call in ipairs(delta.tool_calls) do
        local event = call_event(call)
        if event then
          out[#out + 1] = event
        end
      end
    end
  end

  -- 用量通常和 `finish_reason` 同一帧到达，排在 stop 之前，收尾时才有成本可记。
  if type(parsed.usage) == "table" then
    out[#out + 1] = usage_event(parsed.usage)
  end

  local reason = choice and choice.finish_reason
  if type(reason) == "string" and reason ~= "" then
    out[#out + 1] = { kind = "stop", reason = reason }
  end
  return out
end

--- 一帧里的全部内部事件（没有内容时是空表）。
function M.all(event)
  local data = type(event) == "table" and event.data or nil
  if type(data) ~= "string" then
    error("llm.sse: 期待 host.net.stream 给的 {event, data} 帧", 3)
  end
  data = trim(data)
  if data == "" then
    return {}
  end
  if data == "[DONE]" then
    return { { kind = "stop" } }
  end
  -- `host.json_decode` 在 JSON 坏掉时是**抛**而不是 `nil, err`（session.lua 里也踩过
  -- 同一条）。少了 pcall，网关吐半截 JSON 或 HTML 错误页时整个回合会以一句
  -- "runtime error: expected value at line 1 column 1" 崩掉，上面那层看不到
  -- "stream 里报了个错"；而这里的两行兜底正是为这种情况写的。
  local ok, parsed, decode_err = pcall(host.json_decode, data)
  if not ok then
    parsed, decode_err = nil, parsed
  end
  -- 只取第一行：宿主抛出来的错误是带整段 Lua 栈回溯的对象（"…\nstack traceback:\n…"），
  -- `tostring` 之后原样塞进错误信息会让界面上一条"这一帧坏 JSON"占掉十几行，
  -- 真正该看的（哪一行第几列）反而被埋在中间。先 tostring 再切 —— 这一步之前写成
  -- `type(err) == "string"`，而宿主抛的是 userdata，等于没生效。
  decode_err = tostring(decode_err or "无原因"):match("^[^\n]*") or ""
  if parsed == nil then
    return nil, ("llm.sse: 这一帧解不成 JSON（%s）：%s"):format(decode_err, data:sub(1, 200))
  end
  if type(parsed) ~= "table" then
    return nil, ("llm.sse: 这一帧不是对象：%s"):format(data)
  end
  -- 报出来而不是跳过：静默丢一帧错误会让半截答案看起来像完整答案。
  if parsed.error ~= nil then
    return nil, error_text(parsed.error)
  end
  return frame_events(parsed)
end

--- 一帧的第一个内部事件；还有别的片段时，第二个返回值是剩下的那些。
function M.sse(event)
  local events, err = M.all(event)
  if events == nil then
    return nil, err
  end
  local rest = {}
  for i = 2, #events do
    rest[i - 1] = events[i]
  end
  return events[1], #rest > 0 and rest or nil
end

setmetatable(M, {
  __call = function(_, event)
    return M.sse(event)
  end,
})

return M
