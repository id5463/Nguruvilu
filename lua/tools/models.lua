-- delegate_models：子代理（delegate）能用哪些供应商、各家有哪些模型、key 有没有。
--
-- 是 delegate 的下属工具（不单独做全局 models 工具）：模型在派子代理前调一次，
-- 就知道 delegate 的 provider / model 参数能填什么。key 只报"有/无/从哪来"，绝不显示值。

local M = {}

local function session_now()
  local scope = package.loaded["pack.scope"]
  if type(scope) == "table" and type(scope.session) == "function" then
    local ok, id = pcall(scope.session)
    if ok and type(id) == "string" and id ~= "" then return id end
  end
  local env = type(host.env) == "function" and host.env("NGU_SESSION") or nil
  return type(env) == "string" and env ~= "" and env or nil
end

local function module(name)
  local found = package.loaded[name]
  if type(found) == "table" then return found end
  local ok, loaded = pcall(require, name)
  return ok and type(loaded) == "table" and loaded or nil
end

local text_util = require("text")

local function clip(value, limit)
  return text_util.clip(value, limit)
end

function M.delegate_models()
  local env = type(host.env) == "function" and host.env or function() return nil end
  local store = module("settings")
  local route = {}
  if store and type(store.route) == "function" then
    local ok, got = pcall(store.route, session_now())
    if ok and type(got) == "table" then route = got end
  end
  local cfg = {}
  if store and type(store.read) == "function" then
    local ok, got = pcall(store.read, "providers")
    if ok and type(got) == "table" then cfg = got end
  end
  local creds = {}
  if store and type(store.credentials) == "function" then
    local ok, got = pcall(store.credentials)
    if ok and type(got) == "table" then creds = got end
  end
  local idm = module("llm.providers")
  local catalog = module("llm.catalog")

  local head, seen = {}, {}
  local function add(id, is_builtin)
    if type(id) ~= "string" or id == "" or seen[id] then return end
    seen[id] = true
    head[#head + 1] = { id = id, builtin = is_builtin }
  end
  if idm and type(idm.list) == "function" then
    for _, id in ipairs(idm.list()) do add(id, true) end
  end
  local extra = {}
  for id in pairs(cfg) do if type(id) == "string" and not seen[id] then extra[#extra + 1] = id end end
  table.sort(extra)
  for _, id in ipairs(extra) do add(id, false) end

  local function env_key(provider, decl)
    local guess = "NGU_" .. provider:upper():gsub("[^%w]", "_") .. "_API_KEY"
    local value = env(guess)
    if type(value) == "string" and value ~= "" then return guess end
    if decl and type(decl.env_keys) == "table" then
      for _, name in ipairs(decl.env_keys) do
        local got = env(name)
        if type(got) == "string" and got ~= "" then return name end
      end
    end
    return nil
  end

  local lines = {}
  -- 模型清单只报**调用名**（API 请求里 model= 该填的那个值）：
  --   来源 = 当前路由的 model、网关 /models 缓存（models.json 的 id）、
  --          settings.providers[id].models（用户显式写下的调用名）。
  -- 手写静态清单（lua/llm/providers.lua 的 models）不再报给模型：它没 API 实测、
  -- 也不保证在你的网关可用（真实事故：AI 照抄 deepseek-v4.1-flash，你的网关要
  -- deepseek/deepseek-v4.1-flash —— 报了个"模型命名"，不是"调用名"）。
  local function ids_of(base)
    local out, seen = {}, {}
    if type(base) ~= "string" or base == "" or type(catalog) ~= "table"
      or type(catalog.list) ~= "function" then return out end
    local ok, items = pcall(catalog.list, host.home, base)
    if ok and type(items) == "table" then
      for _, one in ipairs(items) do
        local id = type(one) == "table" and one.id or nil
        if type(id) == "string" and id ~= "" and not seen[id] then
          seen[id] = true
          out[#out + 1] = id
        end
      end
    end
    return out
  end

  lines[#lines + 1] = ("当前路由：provider=%s  api=%s"):format(
    tostring(route.provider or "?"), tostring(route.api or "?"))
  lines[#lines + 1] = ("  base_url=%s  key=%s"):format(
    tostring(route.base_url or "（空）"),
    route.key ~= nil and tostring(route.key_from or "有") or "无")
  lines[#lines + 1] = ("  当前模型调用名：%s（delegate 不给 provider/model 时就用它）"):format(
    tostring(route.model or "?"))
  local route_base = type(route.base_url) == "string" and route.base_url or ""
  local route_ids = ids_of(route_base)
  if #route_ids > 0 then
    local show = {}
    for i = 1, math.min(#route_ids, 12) do show[#show + 1] = route_ids[i] end
    if #route_ids > 12 then show[#show + 1] = ("…共 %d 个"):format(#route_ids) end
    lines[#lines + 1] = ("  当前网关 /models 缓存的调用名（%d 个）：%s"):format(#route_ids, table.concat(show, ", "))
  else
    lines[#lines + 1] = "  （当前 base_url 没有 /models 缓存：拉一次 `ngu routes --refresh`；不拉就只能用上面的当前调用名）"
  end
  lines[#lines + 1] = ""
  lines[#lines + 1] = ("delegate 可用的供应商（%d 家，provider 参数用 id；模型参数用调用名）："):format(#head)

  for _, item in ipairs(head) do
    local id = item.id
    local row = type(cfg[id]) == "table" and cfg[id] or {}
    local decl = nil
    if idm and type(idm.get) == "function" then
      local ok, got = pcall(idm.get, id)
      if ok and type(got) == "table" then decl = got end
    end
    local name = row.name or (decl and decl.name) or id
    local base = row.base_url or (decl and decl.base_url) or ""
    if type(base) ~= "string" then base = "" end
    local api = row.api or (decl and decl.api) or "openai-completions"
    local configured = {}
    if type(row.models) == "table" then
      for _, one in ipairs(row.models) do
        if type(one) == "string" and one ~= "" then configured[#configured + 1] = one end
      end
    end
    local cached = ids_of(base)
    local keystate = "无"
    if type(creds[id]) == "string" and creds[id] ~= "" then
      keystate = "有（credentials:" .. id .. "）"
    else
      local from_env = env_key(id, decl)
      if from_env then keystate = "有（环境变量 " .. from_env .. "）" end
    end
    if route.provider == id and route.key ~= nil then
      keystate = "有（当前路由：" .. tostring(route.key_from or "?") .. "）"
    end
    local parts = {}
    if #configured > 0 then
      parts[#parts + 1] = "settings.providers." .. id .. ".models：" .. table.concat(configured, ", ")
    end
    if #cached > 0 then
      local show = {}
      for i = 1, math.min(#cached, 12) do show[#show + 1] = cached[i] end
      if #cached > 12 then show[#show + 1] = ("…共 %d 个"):format(#cached) end
      parts[#parts + 1] = ("网关 /models 缓存（%d 个）：%s"):format(#cached, table.concat(show, ", "))
    end
    lines[#lines + 1] = ("  %s %s（%s） base=%s api=%s key=%s"):format(
      route.provider == id and "*" or "-", id, tostring(name),
      base ~= "" and base or "（空，未配）", tostring(api), keystate)
    if #parts > 0 then
      lines[#lines + 1] = "      模型调用名：" .. table.concat(parts, "；")
    else
      lines[#lines + 1] = ("      模型调用名：（没有真实来源：未配 settings.providers.%s.models，也没有这个 base_url 的 /models 缓存；"
        .. "先 `ngu routes --refresh` 或配 providers —— 内置手写示例清单不作为可用调用名报给你）"):format(id)
    end
  end
  lines[#lines + 1] = ""
  lines[#lines + 1] = "用法：delegate { task=\"…\", provider=\"<id>\", model=\"<调用名>\" }；不给 provider/model 就按当前路由（即上面的当前模型调用名）。"
  return clip(table.concat(lines, "\n"), 8000)
end

return M
