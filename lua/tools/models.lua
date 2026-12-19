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

local function clip(text, limit)
  text = tostring(text or "")
  if #text <= limit then return text end
  return text:sub(1, limit) .. "…"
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
  lines[#lines + 1] = ("当前路由：provider=%s  model=%s  api=%s"):format(
    tostring(route.provider or "?"), tostring(route.model or "?"), tostring(route.api or "?"))
  lines[#lines + 1] = ("  base_url=%s  key=%s"):format(
    tostring(route.base_url or "（空）"),
    route.key ~= nil and tostring(route.key_from or "有") or "无")
  lines[#lines + 1] = ""
  lines[#lines + 1] = ("delegate 可用的供应商（%d 家，provider 参数用 id）："):format(#head)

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
    local models, mseen = {}, {}
    local function addmodel(one)
      if type(one) == "string" and one ~= "" and not mseen[one] then
        mseen[one] = true
        models[#models + 1] = one
      end
    end
    if type(row.models) == "table" then for _, one in ipairs(row.models) do addmodel(one) end end
    if decl and type(decl.models) == "table" then for _, one in ipairs(decl.models) do addmodel(one) end end
    if base ~= "" and catalog and type(catalog.list) == "function" then
      local ok, items = pcall(catalog.list, host.home, base)
      if ok and type(items) == "table" then
        for _, one in ipairs(items) do addmodel(type(one) == "table" and one.id or nil) end
      end
    end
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
    local show = {}
    for i = 1, math.min(#models, 12) do show[#show + 1] = models[i] end
    if #models > 12 then show[#show + 1] = ("…共 %d 个"):format(#models) end
    lines[#lines + 1] = ("  %s %s（%s） base=%s api=%s key=%s"):format(
      route.provider == id and "*" or "-", id, tostring(name),
      base ~= "" and base or "（空，未配）", tostring(api), keystate)
    lines[#lines + 1] = "      模型：" .. (#show > 0 and table.concat(show, ", ") or "（未声明；可用 ngu routes --refresh 拉 /models）")
  end
  lines[#lines + 1] = ""
  lines[#lines + 1] = "用法：delegate { task=\"…\", provider=\"<id>\", model=\"<模型名>\" }；不给 provider 就按当前路由。"
  return clip(table.concat(lines, "\n"), 8000)
end

return M
