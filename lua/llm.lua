-- 模型通信的门面：谁在跟模型说话，由这里决定。
--
-- # 为什么要有这一层
--
-- 上层（agent.loop）不该知道请求是发到 OpenAI 还是 Anthropic 的形状——它只知道
-- "发一段历史，收回文本和工具调用"。协议实现在 `llm/api/*`，按 `model.api` 选。
--
-- 兄弟模块从 `opts.deps` 或 `package.loaded` 取：包换掉一个 api 实现之后，
-- 下一次请求就该走新的那一份，`require` 会把它绑死在旧的上面。

local M = {}

local function dep(name)
  return package.loaded["llm." .. name] or package.loaded[name]
end

local APIs = {
  ["openai-completions"] = "llm.api.openai-completions",
  ["openai-responses"] = "llm.api.openai-responses",
  ["anthropic-messages"] = "llm.api.anthropic-messages",
  ["google-generative"] = "llm.api.google-generative",
}

--- 一个模型该走哪个实现。
---
--- `api` 字段是权威：同一个 provider 可以有两种实现（Azure 就是），
--- 所以不能靠 provider 名字猜。
function M.api_of(model, opts)
  local name = model and model.api
  if name == nil then
    -- 没写 `api` 的模型按 OpenAI 兼容处理：这是绝大多数网关的形状。
    name = "openai-completions"
  end
  local module_name = APIs[name]
  if module_name == nil then
    error(("llm: 不认识的 api %q（支持：%s）")
      :format(tostring(name)), 0)
  end
  if opts and type(opts.deps) == "table" and opts.deps[name] then
    return opts.deps[name]
  end
  local ok, module = pcall(require, module_name)
  if not ok then
    error(("llm: 加载 %q 失败：%s"):format(module_name, tostring(module)), 0)
  end
  return module
end

--- 发一次请求，事件逐条交给 `on_event`。
---
--- 返回 `{text, tool_calls, usage, stop}`：这是上层唯一认的形状。
function M.stream(opts)
  if type(opts) ~= "table" then
    error("llm.stream: 需要一张表", 2)
  end
  local model = opts.model
  if type(model) ~= "string" or model == "" then
    error("llm.stream: 缺 model", 2)
  end

  local deps = opts.deps or {}
  deps.sse = deps.sse or dep("sse")
  deps.toolcalls = deps.toolcalls or dep("toolcalls")
  deps.wire = deps.wire or dep("wire")

  local api = M.api_of(opts.api or { api = opts.api_name }, { deps = deps })
  -- 整张 opts 浅拷贝过去，而不是手写白名单。
  --
  -- 之前这里是显式 11 个字段的 request 表，把 loop 从设置读出来并传下来的
  -- max_tokens（max_output_tokens）、reasoning_effort、extra_body 全漏掉了：
  -- 上层传了、设置里也写了，api 实现（anthropic / google / wire）里也都写了对应的
  -- 字段逻辑，但到他们手里 opts.max_tokens 永远是 nil —— 设置对请求体等于没生效
  -- （"reasoning_effort 一直没发出去"、"max_tokens 发不出去"那两条就是这么来的）。
  -- 白名单每加一个请求字段就得改一次，漏一次就静默失效；改成透传，协议实现各取所需。
  local request = {}
  for key, value in pairs(opts) do request[key] = value end
  request.model = model
  request.deps = deps
  request.on_event = opts.on_event
  return api.stream(request)
end

return M
