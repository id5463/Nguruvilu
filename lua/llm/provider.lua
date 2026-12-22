-- 按 `model.api` 选 `llm/api/*` 的实现，并把 base_url 和凭据摆好。
--
-- 查表键是 (provider, api) 两级而不是 provider 一级：Azure 一个厂商名下同时卖
-- OpenAI 和 Claude 两种形状，连鉴权头都不一样。

local M = {}

local BEARER = { header = "Authorization", scheme = "Bearer" }

-- `base_url` 里的 `{...}` 由 model 上的同名字段填：Azure 的 resource/deployment
-- 就是这样，缺了它用户得自己拼一遍租户 URL。
local APIS = {
  ["openai-completions"] = { module = "llm.api.openai-completions",
    auth = BEARER, env = { "OPENAI_API_KEY" } },
  ["anthropic-messages"] = { module = "llm.api.anthropic-messages",
    auth = { header = "x-api-key" }, env = { "ANTHROPIC_API_KEY" } },
  ["openai-responses"] = { module = "llm.api.openai-responses",
    auth = BEARER, env = { "OPENAI_API_KEY" } },
  -- Google 的原生协议用 x-goog-api-key（不是 Bearer），base_url 到 /v1beta 为止。
  ["google-generative"] = { module = "llm.api.google-generative",
    auth = { header = "x-goog-api-key" }, env = { "GEMINI_API_KEY", "GOOGLE_API_KEY" },
    base_url = "https://generativelanguage.googleapis.com/v1beta" },
  ["azure/openai-completions"] = { module = "llm.api.openai-completions",
    auth = { header = "api-key", query = { ["api-version"] = "2024-10-21" } },
    env = { "AZURE_OPENAI_API_KEY", "AZURE_API_KEY" },
    base_url = "https://{resource}.openai.azure.com/openai/deployments/{deployment}" },
  ["azure/anthropic-messages"] = { module = "llm.api.anthropic-messages",
    auth = { header = "x-api-key", query = { ["api-version"] = "2025-01-01-preview" } },
    env = { "AZURE_ANTHROPIC_API_KEY", "AZURE_API_KEY" },
    base_url = "https://{resource}.services.ai.azure.com/anthropic/v1" },
}

-- 同一个形状各家写法不同：声明表写 "openai"，设置里可能写 "claude"。
local ALIAS = {
  openai = "openai-completions", chat = "openai-completions",
  ["chat-completions"] = "openai-completions", completions = "openai-completions",
  anthropic = "anthropic-messages", claude = "anthropic-messages",
  messages = "anthropic-messages", azure = "azure/openai-completions",
  responses = "openai-responses", ["openai-responses"] = "openai-responses",
  gemini = "google-generative", google = "google-generative",
  generativelanguage = "google-generative", ["google-generative"] = "google-generative",
}

local KNOWN = {}
for id in pairs(APIS) do KNOWN[#KNOWN + 1] = id end
table.sort(KNOWN)
KNOWN = table.concat(KNOWN, ", ")

-- 查表之前先把名字归一：首尾空白去掉、小写化。见 `resolve` 的注释。
local function trim_lower(text)
  if type(text) ~= "string" then return nil end
  local one = text:match("^%s*(.-)%s*$")
  if one == nil or one == "" then return nil end
  return one:lower()
end

-- `require` 会把本文件绑死在装配那一刻的那份兄弟模块上，包换掉就不生效，
-- 所以只查 `package.loaded`，并允许调用方从 deps 直接传。
local function declaration(name, deps)
  local module = deps.providers or package.loaded["llm.providers"]
  if type(name) ~= "string" or type(module) ~= "table" or type(module.get) ~= "function" then
    return nil
  end
  local ok, found = pcall(module.get, name)
  return ok and type(found) == "table" and found or nil
end

-- 厂商变体优先于形状默认：Azure 的凭据头只有在这里才查得到。
--
-- 大小写与首尾空白不决定认不认得：`providers.lua` 的 `get` 已经这么做了（"名字来自
-- 配置、命令行和包，大小写与首尾空格不该决定认不认得"），同一条规矩得管到这里 ——
-- 设置的 `api` 写着 `"Azure"`、`"Claude"` 的人不该收到一句"缺 Azure 的实现
-- llm.api.Azure"。之前这里直接拿原串查表，于是 `api="Azure"` 一把抛错。
local function resolve(api, provider)
  local id = trim_lower(api)
  id = ALIAS[id] or id
  -- provider 也要归一：`"  "` 在 Lua 里是真值，直接拼会得到 "  /anthropic-messages"，
  -- 查不到表 —— 更糟的是 `trim_lower` 返回 nil 时 `..` 直接抛（试过：
  -- `attempt to concatenate a nil value`）。空白 provider 等于"没指定"。
  local who = trim_lower(provider)
  local pair = who and (who .. "/" .. id)
  return (pair and APIS[pair]) and pair or id
end

-- 空串在 Lua 里是真值，`or` 链会被它挡住：声明表用 `""` 表示"这里没配"，
-- 必须落到下一层而不是当成 base_url。
local function first_text(...)
  for i = 1, select("#", ...) do
    local value = select(i, ...)
    if type(value) == "string" and value ~= "" then
      return value
    end
  end
end

local function fill(template, model)
  return (template:gsub("{(%w+)}", function(name)
    local value = model[name]
    if type(value) ~= "string" or value == "" then
      error(("provider.of: base_url %q 里的 {%s} 没有值"):format(template, name), 0)
    end
    return value
  end):gsub("/+$", ""))
end

local function env_of(deps)
  -- 契约 3.5 的 host.env 宿主还没装；少这一层就退回 os.getenv，
  -- 否则配在环境变量里的 key 永远读不到。
  if type(deps.env) == "function" then return deps.env end
  if type(host) == "table" and type(host.env) == "function" then return host.env end
  return os.getenv
end

local function from_env(lists, env)
  for _, names in ipairs(lists) do
    for _, name in ipairs(type(names) == "string" and { names } or names) do
      local value = env(name)
      if type(value) == "string" and value ~= "" then
        return value, "env:" .. name
      end
    end
  end
end

-- 显式给的 key 压过环境变量：同一个进程里试两个厂商时，环境里那份是别人的。
-- 缺的那一层用 `{}` 占位：`ipairs` 撞上 nil 就停，会把后面的层一起丢掉。
local function credential(model, decl, spec, env)
  if type(model.api_key) == "string" and model.api_key ~= "" then
    return model.api_key, "model"
  end
  return from_env({ model.env_keys or model.env_key or {}, decl and decl.env_keys or {},
    spec.env or {} }, env)
end

--- `model` 上的事实 → 一次请求要的路线信息；`api_module` 就是要调的实现。
---
--- 缺 api 或缺 base_url 一律抛错：两者都没有可靠的默认值，猜一个只会换来一个
--- 404，或者一封发到别人服务器上的历史。
function M.of(model, deps)
  if type(model) ~= "table" then
    error("provider.of: 参数必须是模型表 { model, api, base_url, ... }", 2)
  end
  deps = type(deps) == "table" and deps or {}

  local decl = declaration(model.provider, deps)
  local api = first_text(model.api, decl and decl.api)
  if not api then
    error(("provider.of: model.api 是空的（已知形状：%s）"):format(KNOWN), 2)
  end
  local id = resolve(api, model.provider)
  -- 厂商变体剥成形状：调用方要判断的是协议，`azure/openai-completions` 走的就是 OpenAI。
  local shape = id:match("^[^/]+/(.+)$") or id
  local spec = APIS[id] or { module = "llm.api." .. shape, auth = BEARER }

  local base = first_text(model.base_url, decl and decl.base_url, spec.base_url)
  if not base then
    error(("provider.of: %s 没有 base_url，model 和厂商声明里都没有（已知形状：%s）")
      :format(id, KNOWN), 2)
  end

  local modules = type(deps.modules) == "table" and deps.modules or {}
  local impl = modules[id] or package.loaded[spec.module]
  if type(impl) ~= "table" then
    error(("provider.of: 缺 %s 的实现 %s，请先加载它或从 deps.modules.%s 传进来")
      :format(id, spec.module, id), 0)
  end

  local key, source = credential(model, decl, spec, env_of(deps))
  return {
    api = shape,
    base_url = fill(base, model),
    auth = { header = spec.auth.header, scheme = spec.auth.scheme, key = key,
      source = source, query = spec.auth.query },
    api_module = impl,
  }
end

return M
