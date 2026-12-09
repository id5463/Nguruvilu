-- 内部消息 → OpenAI Chat Completions 请求体。
--
-- 这里故意不 require message：装配点只认 `init.lua`，而 llm 层要能在包换掉
-- message 之后照旧工作，所以转换逻辑自己留一份。

local M = {}

local function is_list(t)
  return type(t) == "table" and #t > 0
end

local function image_part(img)
  if type(img) == "string" then
    img = { url = img }
  end
  if not img.url then
    -- 缺 url 的附件会让整个请求 400，而且它本身表达不了任何东西。
    return nil
  end
  local out = { type = "image_url", image_url = { url = img.url } }
  if img.detail then
    out.image_url.detail = img.detail
  end
  return out
end

local function user_parts(content, images)
  local parts = {}
  if content ~= nil and content ~= "" then
    parts[1] = { type = "text", text = content }
  end
  for _, img in ipairs(images) do
    local part = image_part(img)
    if part then
      parts[#parts + 1] = part
    end
  end
  return parts
end

local function wire_call(call)
  if call["function"] then
    return call
  end
  return {
    id = call.id,
    type = "function",
    ["function"] = {
      name = call.name,
      -- 有的端点拒绝 `arguments: null`，空调用语义上就是 `{}`。
      arguments = call.arguments or "{}",
    },
  }
end

local function assistant(msg)
  local out = { role = "assistant" }
  local calls = is_list(msg.tool_calls)
  -- 带 tool_calls 时空串要省掉：这类端点只接受 null，不接受 ""。
  if msg.content ~= nil and not (calls and msg.content == "") then
    out.content = msg.content
  end
  if calls then
    out.tool_calls = {}
    for i, call in ipairs(msg.tool_calls) do
      out.tool_calls[i] = wire_call(call)
    end
  end
  return out
end

local function one(msg)
  local role = msg.role
  if role == "assistant" then
    return assistant(msg)
  end
  if role == "user" then
    -- 已经是 parts 形状的直接透传：装配点可能把上游转好的内容再送进来。
    if type(msg.content) == "table" then
      return { role = "user", content = msg.content }
    end
    if is_list(msg.images) then
      local parts = user_parts(msg.content, msg.images)
      if #parts > 0 then
        return { role = "user", content = parts }
      end
    end
  end
  local out = { role = role }
  -- `name` 不发给模型：`tool_call_id` 已经把它和那次调用对上了。
  if role == "tool" then
    out.tool_call_id = msg.tool_call_id
  end
  if msg.content ~= nil then
    out.content = msg.content
  end
  return out
end

local function messages(list)
  if list == nil then
    return {}
  end
  if type(list) ~= "table" then
    error("wire: messages 必须是数组", 0)
  end
  local out = {}
  for i, msg in ipairs(list) do
    if type(msg) ~= "table" or msg.role == nil then
      error(("wire: 第 %d 条消息缺 role"):format(i), 0)
    end
    out[i] = one(msg)
  end
  return out
end

local function system_prefix(system)
  if system == nil or system == "" then
    return nil
  end
  if type(system) == "string" then
    return { { role = "system", content = system } }
  end
  if type(system) ~= "table" then
    error("wire: system 只能是字符串或消息表", 0)
  end
  if system.role then
    return { one(system) }
  end
  local out = messages(system)
  if #out == 0 then
    return nil
  end
  return out
end

local function tool_def(def)
  local fn = def["function"] or def
  if type(fn.name) ~= "string" or fn.name == "" then
    error("wire: 工具有一项没有 name", 0)
  end
  -- 无参数工具也要给空对象 schema：有的端点拒绝 `parameters: null`。
  local parameters = fn.parameters or fn.schema or { type = "object", properties = {} }
  return {
    type = "function",
    ["function"] = {
      name = fn.name,
      description = fn.description,
      parameters = parameters,
      strict = fn.strict,
    },
  }
end

local function tools_list(tools)
  if tools == nil then
    return nil
  end
  if type(tools) ~= "table" then
    error("wire: tools 必须是数组", 0)
  end
  local out = {}
  for i, def in ipairs(tools) do
    out[i] = tool_def(def)
  end
  if #out == 0 then
    return nil
  end
  return out
end

--- 内部形状的一次请求 → Chat Completions 请求体。
---
--- `stream` 总是显式写出来，而不是省掉：默认值是 true 的端点会把缓冲客户端
--- 逼着去解析它读不懂的 SSE。
function M.build(req)
  req = req or {}
  if type(req.model) ~= "string" or req.model == "" then
    error("wire: 缺 model", 0)
  end

  local wire = messages(req.messages)
  local prefix = system_prefix(req.system)
  if prefix then
    for i = #prefix, 1, -1 do
      table.insert(wire, 1, prefix[i])
    end
  end

  local body = {
    model = req.model,
    messages = wire,
    stream = req.stream and true or false,
  }

  local tools = tools_list(req.tools)
  if tools then
    body.tools = tools
    -- 不给 tool_choice 时端点默认 `none`，模型就永远不会调工具。
    body.tool_choice = "auto"
  end
  return body
end

-- `llm.wire{...}` 的写法要求模块表可调用，而不只是 `llm.wire.build{...}`。
setmetatable(M, {
  __call = function(_, req)
    return M.build(req)
  end,
})

return M
