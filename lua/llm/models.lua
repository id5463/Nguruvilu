-- 模型 id 是谁家的、说哪种协议、端点在哪、窗口多大。
--
-- # 为什么从 provider 里拆出来
--
-- `provider.of` 要回答的是"这一次请求怎么发"，而"这个 id 属于哪家"是数据：厂商
-- 清单、模型 id、窗口数字都会变，不该和挑鉴权头、填 URL 模板的逻辑同生共死。
-- 拆开以后换厂商清单不动协议层，改协议也不动模型表。
--
-- # 为什么声明表从 `package.loaded` 取
--
-- `require` 会把本文件钉死在装配那一刻的那份 `llm.providers` 上，包换掉就不生效；
-- 所以只查已加载的那份，并允许调用方从 `deps` 直接传。

local M = {}

-- 内核默认模型。`default()` 优先读 settings，这里只是 settings 还没装上时的兜底。
local BUILTIN = "deepseek-v4.1-flash"

-- 问不到窗口时用最低档：猜高了是一整轮对话在厂商那边报错，猜低了只是早压缩一次。
local FLOOR = 32768

-- 声明表没点名某个 id 时按前缀认厂商。只收没歧义的几族：`qwen`、`llama` 在
-- Groq、Together 和自建路由上各是一家，认成固定的那家等于把请求发错地方。
local FAMILY = {
  { "claude", "anthropic" }, { "gpt", "openai" }, { "o1", "openai" },
  { "o3", "openai" }, { "o4", "openai" }, { "deepseek", "deepseek" },
  { "gemini", "google" }, { "grok", "xai" }, { "mistral", "mistral" },
}

-- 名字来自配置、命令行和包，大小写与首尾空格不该决定认不认得。
local function trim(text)
  return (text:match("^%s*(.-)%s*$"))
end

-- 空串在 Lua 里是真值，`or` 链会被它挡住；声明里用 `""` 表示"这里没配"，必须落到
-- 下一层。
local function first_text(...)
  for i = 1, select("#", ...) do
    local value = select(i, ...)
    if type(value) == "string" and value ~= "" then return value end
  end
end

local function declarations(deps)
  if type(deps.providers) == "table" then return deps.providers end
  local module = package.loaded["llm.providers"]
  if type(module) == "table" and type(module.get) == "function"
    and type(module.list) == "function" then
    return module
  end
end

-- 声明表对不认识的名字是抛错而不是返回 nil，所以这里一律 pcall。
local function declaration(module, id)
  local ok, row = pcall(module.get, id)
  return ok and type(row) == "table" and row or nil
end

-- id → 厂商，按声明表现建一次：`resolve` 每一步请求都会被问到，重扫整张表纯属
-- 浪费。缓存跟着模块表走，包换掉之后自然重建。
local index, indexed_from
local function model_index(module)
  if index and indexed_from == module then return index end
  local built = {}
  for _, id in ipairs(module.list()) do
    local row = declaration(module, id)
    for _, model in ipairs(type(row) == "table" and row.models or {}) do
      if type(model) == "string" then built[model:lower()] = id end
    end
  end
  index, indexed_from = built, module
  return built
end

-- 三种认法按可信度排：声明表点名过的最准；`deepseek/xxx` 这种带厂商前缀的路由名
-- 次之；按族猜最后——猜错了错误出现在别人的服务器上。
local function provider_of(id, module)
  local listed = model_index(module)[id:lower()]
  if listed then return listed end
  local prefix = id:match("^([^/]+)/")
  if prefix and declaration(module, prefix) then return prefix:lower() end
  local lower = id:lower()
  for _, family in ipairs(FAMILY) do
    if lower:sub(1, #family[1]) == family[1] then return family[2] end
  end
end

-- 窗口由 `window` 说了算：它记着 provider 报过的实测值，比表里的猜测可信。没装上
-- 时退回下限，而不是不给数——压缩判定一问一答的路上不该出现"查不到"。
local function window_of(id, deps)
  local module = deps.window or package.loaded["window"]
  if type(module) == "table" and type(module.of) == "function" then
    local ok, tokens = pcall(module.of, id)
    if ok and type(tokens) == "number" and tokens > 0 then return tokens end
  end
  return FLOOR
end

-- 给一份新表：调用方排序或往里塞东西，不该改动全进程共享的那份声明。
local function keys_of(row)
  local out = {}
  for _, name in ipairs(type(row.env_keys) == "table" and row.env_keys or {}) do
    if type(name) == "string" and name ~= "" then out[#out + 1] = name end
  end
  if #out == 0 and type(row.env_key) == "string" and row.env_key ~= "" then
    out[1] = row.env_key
  end
  return out
end

--- 一个模型 id 该怎么走：协议、端点、取 key 的环境变量、窗口。
---
--- 认不出来直接报错，不返回 nil：调用方拿着 nil 去拼 URL，得到的错误离"名字写错
--- 了"很远。`base_url` 允许是空串——那表示这家没有通用端点（Azure 按部署拼），
--- 由 `provider.of` 用它自己的内置模板补上。
function M.resolve(name, deps)
  deps = type(deps) == "table" and deps or {}
  local id = type(name) == "string" and trim(name) or ""
  if id == "" then
    error("models.resolve: 模型名必须是非空字符串", 2)
  end

  local module = declarations(deps)
  if not module then
    error("models.resolve: 没有厂商声明表，先加载 llm.providers 或从 deps.providers 传进来", 2)
  end

  -- `deps.provider` 是显式指认：Azure 的部署名是用户自己起的，任何表都猜不出来，
  -- 只能由知道"这条请求发往哪家"的调用方说。小写化是为了和前缀/族两条路给出同一个
  -- 键——调用方从配置里读到 "Azure" 不该落到另一家去。
  local hint = type(deps.provider) == "string" and trim(deps.provider):lower() or ""
  local provider = first_text(hint) or provider_of(id, module)
  if not provider then
    error(("models.resolve: 认不出 %q 是谁家的（知道的厂商：%s）")
      :format(id, table.concat(module.list(), ", ")), 2)
  end
  local row = declaration(module, provider)
  if not row then
    error(("models.resolve: %q 看着是 %s 家的，但声明表里没有这家"):format(id, provider), 2)
  end

  -- 声明没写协议就是通用协议：`llm.providers` 的约定正是"能走 Chat Completions 的
  -- 一律指它"，同一条规矩不写在两处。
  return {
    provider = type(row.id) == "string" and row.id ~= "" and row.id or provider,
    model = id,
    api = first_text(row.api) or "openai-completions",
    base_url = first_text(row.base_url) or "",
    env_keys = keys_of(row),
    window = window_of(id, deps),
  }
end

--- 没人指明模型时用哪个。
---
--- 设置里配了就是那个：用户选了模型之后还回内核默认，等于把那个选择吞掉。
--- settings 没装上或读不出来时退回内置默认，它和 `settings` 的默认值是同一条。
function M.default(deps)
  deps = type(deps) == "table" and deps or {}
  local module = deps.settings or package.loaded["settings"]
  if type(module) == "table" and type(module.read) == "function" then
    local ok, model = pcall(module.read, "model")
    if ok and type(model) == "string" and model:match("%S") then return trim(model) end
  end
  return BUILTIN
end

return M
