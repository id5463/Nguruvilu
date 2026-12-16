-- 各家厂商的声明：端点、从哪个环境变量拿 key、说哪种协议、有哪几个常用模型。
--
-- 这里只有数据，没有逻辑。拼 URL、选鉴权头、重试都是 `llm.provider` 的事；
-- 它们要能各自被包替换，所以不能长在这张表上。

local M = {}

-- `api` 是协议名，指向 `llm/api/<api>.lua`。能走 Chat Completions 的厂商一律指它，
-- 因为那是内核唯一实现过的通用协议；声明一个没有对应文件的协议，等于把"没做"
-- 说成"能用"——调用时才发现，比一开始就报错贵得多。
local ROWS = {
  {
    id = "openai", name = "OpenAI",
    base_url = "https://api.openai.com/v1",
    env_keys = { "OPENAI_API_KEY" },
    api = "openai-completions",
    models = { "gpt-5.2", "gpt-5.1", "gpt-5-mini" },
  },
  {
    id = "deepseek", name = "DeepSeek",
    base_url = "https://api.deepseek.com/v1",
    env_keys = { "DEEPSEEK_API_KEY" },
    api = "openai-completions",
    models = { "deepseek-v4.1-flash", "deepseek-v4-pro-0813" },
  },
  {
    id = "anthropic", name = "Anthropic",
    base_url = "https://api.anthropic.com/v1",
    env_keys = { "ANTHROPIC_API_KEY" },
    api = "anthropic-messages",
    models = { "claude-opus-4-7", "claude-sonnet-4-6", "claude-haiku-4-5" },
  },
  {
    id = "google", name = "Google",
    -- 原生 generateContent（llm/api/google-generative.lua）；OpenAI 兼容端点仍能走，
    -- 但那要显式把 api 改成 openai-completions + 那个 /openai 后缀的 base_url。
    base_url = "https://generativelanguage.googleapis.com/v1beta",
    env_keys = { "GEMINI_API_KEY", "GOOGLE_API_KEY" },
    api = "google-generative",
    models = { "gemini-3.1-pro-preview", "gemini-2.5-pro", "gemini-2.5-flash" },
  },
  {
    id = "groq", name = "Groq",
    base_url = "https://api.groq.com/openai/v1",
    env_keys = { "GROQ_API_KEY" },
    api = "openai-completions",
    models = { "qwen/qwen3.6-27b", "llama-3.3-70b-versatile" },
  },
  {
    id = "xai", name = "xAI",
    base_url = "https://api.x.ai/v1",
    env_keys = { "XAI_API_KEY" },
    api = "openai-completions",
    models = { "grok-4.6", "grok-4.5" },
  },
  {
    id = "mistral", name = "Mistral",
    base_url = "https://api.mistral.ai/v1",
    env_keys = { "MISTRAL_API_KEY" },
    api = "openai-completions",
    models = { "mistral-large-latest", "mistral-medium-latest", "mistral-small-latest" },
  },
  {
    id = "together", name = "Together",
    base_url = "https://api.together.ai/v1",
    env_keys = { "TOGETHER_API_KEY" },
    api = "openai-completions",
    models = { "meta-llama/Llama-3.3-70B-Instruct-Turbo", "deepseek-ai/DeepSeek-V3" },
  },
  {
    id = "azure", name = "Azure OpenAI",
    -- 空串而不是猜一个：端点里带资源名和部署名，猜出来的地址连 401 都不是，是 404。
    base_url = "",
    env_keys = { "AZURE_OPENAI_API_KEY", "AZURE_API_KEY" },
    api = "openai-completions",
    models = {},
  },
}

local BY_ID, IDS = {}, {}
for i, row in ipairs(ROWS) do
  BY_ID[row.id] = row
  IDS[i] = row.id
end

local function copy_list(items)
  local out = {}
  for i, item in ipairs(items) do
    out[i] = item
  end
  return out
end

-- 每次给一份新的：调用方把 env_keys 排序或往 models 里塞东西，不该改动
-- 全进程共享的那张声明。
local function copy_of(row)
  return {
    id = row.id,
    name = row.name,
    base_url = row.base_url,
    env_keys = copy_list(row.env_keys),
    api = row.api,
    models = copy_list(row.models),
  }
end

-- 名字来自配置、命令行和包，大小写与首尾空格不该决定认不认得。
local function key_of(name)
  local text = type(name) == "string" and name:match("^%s*(.-)%s*$") or nil
  if text == nil or text == "" then
    error(("providers: 厂商名必须是非空字符串，收到 %s"):format(tostring(name)), 3)
  end
  return text:lower()
end

--- 一家厂商的声明，`name` 不区分大小写和首尾空格。
---
--- 不知道的名字直接报错并列出全部：返回 nil 会让调用方在下一步拿着 nil 拼 URL，
--- 错误就离"名字写错了"很远。
function M.get(name)
  local key = key_of(name)
  local row = BY_ID[key]
  if not row then
    error(("providers: 不认识 %q，只有 %s"):format(key, table.concat(IDS, ", ")), 2)
  end
  return copy_of(row)
end

--- 全部厂商 id，按声明顺序。
---
--- 顺序固定而不是 `pairs` 遍历：这个列表会进菜单、进日志、进测试断言，顺序抖一下
--- 就等于"什么都没改"的两次运行输出不一样。
function M.list()
  return copy_list(IDS)
end

return M
