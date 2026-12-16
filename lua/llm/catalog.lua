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
  local out = { { "content-type", "application/json" } }
  if type(key) == "string" and key ~= "" then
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
  local api = opts.api or "openai-completions"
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
    api = opts.api or "openai-completions",
    items = items,
  }
  M.save(home, doc)
  return items
end

return M
