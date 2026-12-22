-- 模型清单：从各家的 `/models` 拉回来，别再手输模型名。
--
-- # 三家的 `/models` 形状不一样
--
--   openai-completions / openai-responses : GET {base}/models  → {data=[{id,name,context_length,supported_endpoints}]}
--        （commandcode 这家网关给的字段最全：supported_endpoints 说了这个模型吃哪几种协议）
--   anthropic-messages                    : GET {base}/models  → {data=[{id,display_name}]}
--   google-generative                     : GET {base}/models  → {models=[{name="models/gemini-…",displayName,inputTokenLimit}]}
--
-- 鉴权也不一样：Bearer / x-api-key(+anthropic-version) / x-goog-api-key。
--
-- # 缓存
--
-- 结果存进 `<home>/models.json`，按 base_url 分块：
--   { ["https://…"] = { at = <unix>, api = "…", items = [ {id,name,context,endpoints} ] } }
-- 这样界面和 settings 不用每次发请求，`ngu routes --refresh` 才真去拉。

local M = {}

local function trim(text)
  return (tostring(text or ""):gsub("^%s+", ""):gsub("%s+$", ""))
end

-- 清单这一层按形状决定"发哪种鉴权头 / 怎么读响应"，所以名字得先归一。
--
-- 同一条规矩在 `llm.providers.get`（大小写不决定认不认得）和 `llm.lua` 的 ALIAS 里
-- 都写着；这里之前是直接 `api == "anthropic-messages"` 比字符串，于是设置里写
-- `"Claude"` 或 `"Anthropic-Messages"` 时：发给 Anthropic 端点的是
-- `authorization: Bearer`（它只认 `x-api-key`，回 401），而响应也按 OpenAI 的分支
-- 去读 `name` 而不是 `display_name`（模型名变成空）。
--
-- 只收形状名与最常用的别名，别把 Azure 那类厂商变体引进来：/models 的清单只关心
-- 形状（三家 `/models` 的差别）。
local API_ALIAS = {
  openai = "openai-completions", chat = "openai-completions",
  ["chat-completions"] = "openai-completions", completions = "openai-completions",
  anthropic = "anthropic-messages", claude = "anthropic-messages",
  messages = "anthropic-messages",
  responses = "openai-responses",
  gemini = "google-generative", google = "google-generative",
  generativelanguage = "google-generative",
}
local function shape_of(api)
  local one = trim(api):lower()
  if one == "" then return "openai-completions" end
  return API_ALIAS[one] or one
end

local function cache_path(home)
  return (home or host.home or ".") .. "/models.json"
end

--- 读缓存（没有就是空表）。
function M.load(home)
  local text = host.fs.read(cache_path(home))
  if type(text) ~= "string" then return {} end
  local ok, doc = pcall(host.json_decode, text:gsub("^\239\187\191", ""))
  if not ok or type(doc) ~= "table" then return {} end
  return doc
end

--- 写缓存。
function M.save(home, doc)
  local ok, text = pcall(host.json_encode, doc)
  if ok and type(text) == "string" then host.fs.write(cache_path(home), text) end
end

local function key_of(base_url)
  return trim(base_url):gsub("/+$", "")
end

--- 这个地址是不是"本机/内网"（不需要 key 的那种端点）。
---
--- 为什么要有它：无 key 时到底发不发请求，取决于对面是谁。llama.cpp / Ollama / vLLM
--- 本来就没有 key，那些 `/models` 请求必须照发（本地网关是"模型清单从哪来"最需要的一
--- 类）；而官方端点对没有 key 的 GET 一律 401，`ngu routes --refresh` 于是打出
--- "拉 /models 失败：/models 返回 HTTP 401：{…authentication_error…}" —— 用户从这句
--- 话里读不出"我还没配 key"，只会以为是网关坏了。
local function looks_local(base)
  -- 局部名不叫 host：这文件里 `host` 是全局宿主表，重名会让下一个人以为动到了它。
  local node = base:match("^%a[%w+.%-]*://([^/:]+)") or base:match("^([^/:]+)")
  if type(node) ~= "string" or node == "" then return false end
  node = node:lower():gsub("^%[", ""):gsub("%]$", "")
  if node == "localhost" or node == "127.0.0.1" or node == "::1" or node == "0.0.0.0" then
    return true
  end
  if node:match("^127%.") or node:match("^10%.") or node:match("^192%.168%.") then return true end
  local second = node:match("^172%.(%d+)%.")
  if second and tonumber(second) and tonumber(second) >= 16 and tonumber(second) <= 31 then
    return true
  end
  if node:match("%.local$") or node:match("%.internal$") or node:match("%.lan$") then
    return true
  end
  return false
end

--- 某个 base_url 的模型清单（来自缓存）。
function M.list(home, base_url)
  local doc = M.load(home)
  local block = doc[key_of(base_url)]
  if type(block) ~= "table" or type(block.items) ~= "table" then return {} end
  return block.items
end

--- 缓存里某个模型该走哪种协议（按 supported_endpoints 推）。
---
--- 网关（commandcode）的 supported_endpoints 写得最清楚：
---   只有 /messages           → anthropic-messages
---   有 /chat/completions     → openai-completions（即使也支持 /responses，这条最通用）
---   只有 /responses          → openai-responses
function M.api_for(home, base_url, model_id)
  local items = M.list(home, base_url)
  for _, item in ipairs(items) do
    if item.id == model_id then
      local has = {}
      for _, one in ipairs(type(item.endpoints) == "table" and item.endpoints or {}) do
        has[tostring(one)] = true
      end
      if has["/chat/completions"] then return "openai-completions" end
      if has["/messages"] then return "anthropic-messages" end
      if has["/responses"] then return "openai-responses" end
    end
  end
end

local function headers_for(api, key)
  api = shape_of(api)
  local out = { { "content-type", "application/json" } }
  -- 空白 key 不发鉴权头：`Bearer    ` 与不带一样会被判 401，但多出来的头会让人
  -- 以为鉴权已经给过了。
  if type(key) == "string" and trim(key) ~= "" then
    if api == "anthropic-messages" then
      out[#out + 1] = { "x-api-key", key }
      out[#out + 1] = { "anthropic-version", "2023-06-01" }
    elseif api == "google-generative" then
      out[#out + 1] = { "x-goog-api-key", key }
    else
      out[#out + 1] = { "authorization", "Bearer " .. key }
    end
  end
  return out
end

local function normalize(api, doc)
  -- 归一后按形状分派：`doc` 的三家形状差异太大（Anthropic 用 `display_name`，
  -- Google 用 `name="models/…"` + `inputTokenLimit`），写错分支就整份清单都是空的。
  api = shape_of(api)
  local items = {}
  local function add(item)
    if type(item) == "table" and type(item.id) == "string" and item.id ~= "" then
      items[#items + 1] = item
    end
  end
  local list = doc.data or doc.models
  if type(list) ~= "table" then return items end
  for _, raw in ipairs(list) do
    if type(raw) == "table" then
      if api == "google-generative" then
        local name = trim(raw.name)
        name = name:gsub("^models/", "")
        add({
          id = name,
          name = raw.displayName,
          context = tonumber(raw.inputTokenLimit),
        })
      elseif api == "anthropic-messages" then
        add({
          id = raw.id,
          name = raw.display_name,
        })
      else
        add({
          id = raw.id,
          name = raw.name,
          context = tonumber(raw.context_length),
          endpoints = type(raw.supported_endpoints) == "table" and raw.supported_endpoints or nil,
        })
      end
    end
  end
  return items
end

--- 去拉一份（网络）。返回 items 或 nil, 原因。
function M.fetch(opts)
  opts = type(opts) == "table" and opts or {}
  local base = key_of(opts.base_url)
  if base == "" then return nil, "缺 base_url" end
  local api = shape_of(opts.api)
  -- 没有 key 又不打本机端点：不发这个请求。
  --
  -- 官方端点对无鉴权的 GET 一律 401（实测 anthropic：`HTTP 401：{"type":"error",
  -- "error":{"type":"authentication_error","message":"x-api-key header is required"}}`），
  -- 于是 `ngu routes --refresh` 打出来的是一句"拉 /models 失败：…401…"，用户得从
  -- JSON 里自己读出"还没配 key"。这里先短路：**一句话说清是缺 key**，不打没用的请求。
  -- 本机端点（llama.cpp / Ollama / vLLM）本来就无 key，照发 —— 否则本地网关永远拉不到清单。
  -- 空白也算没 key：`"  "` 在 Lua 里是真值，会挡住短路，然后发一个只带空白的
  -- 鉴权头出去（等于没带），拿回 401 —— 又回到"看不出是缺 key"的老路上。
  local has_key = type(opts.key) == "string" and trim(opts.key) ~= ""
  if not has_key and not looks_local(base) then
    return nil, "还没配 API key：这个地址要鉴权，不带 key 的 /models 只会拿 401。"
      .. "在设置页填 key（或 `ngu config set api_key …` / 设该厂商的环境变量）再刷新"
  end
  local url = base:gsub("/models$", "") .. "/models"
  local response = host.net.request {
    url = url,
    method = "GET",
    headers = headers_for(api, opts.key),
    timeout = tonumber(opts.timeout) or 30,
    proxy = opts.proxy,
  }
  if type(response) ~= "table" then return nil, "请求没回来" end
  if tonumber(response.status) ~= 200 then
    return nil, ("/models 返回 HTTP %s：%s"):format(tostring(response.status), tostring(response.body):sub(1, 160))
  end
  local ok, doc = pcall(host.json_decode, tostring(response.body):gsub("^\239\187\191", ""))
  if not ok or type(doc) ~= "table" then return nil, "响应不是 JSON" end
  local items = normalize(api, doc)
  if #items == 0 then return nil, "响应里没有模型" end
  return items
end

--- 拉一份并写进缓存。
function M.refresh(home, opts)
  local items, err = M.fetch(opts)
  if not items then return nil, err end
  local doc = M.load(home)
  doc[key_of(opts.base_url)] = {
    at = os.time(),
    -- 存归一后的形状名：缓存是给下一个人读的（`api_for` / 界面），
    -- 里面躺着 "Claude" 这种别名会让读的一方又要判一次。
    api = shape_of(opts.api),
    items = items,
  }
  M.save(home, doc)
  return items
end

return M
