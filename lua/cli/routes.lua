-- `ngu routes` —— 这一轮走哪条路，以及有哪些模型可选。
--
-- # 为什么要有它
--
-- 模型名一直在变（`deepseek-v4.1-flash` → `deepseek/deepseek-v4.1-flash` → 哪天又带个
-- 日期尾巴），手输是错的。能问 `/models` 就问。这条命令把"当前路由 + 可用模型"打出来，
-- `--refresh` 顺手把清单拉一遍写进 <home>/models.json（界面那份候选也读它）。

local M = {}

local function trim(text)
  return (tostring(text or ""):gsub("^%s+", ""):gsub("%s+$", ""))
end

local function need(name)
  local module = package.loaded[name]
  if module == nil then
    local ok, loaded = pcall(require, name)
    module = ok and type(loaded) == "table" and loaded or nil
  end
  return module
end

--- 一条路由的 key：凭据文件 → 环境变量兜底。
local function key_of(provider_name, decl)
  local settings = need("settings")
  if type(settings) == "table" and type(settings.credentials) == "function" then
    local ok, creds = pcall(settings.credentials)
    if ok and type(creds) == "table" and provider_name ~= "" then
      local value = creds[provider_name]
      if type(value) == "string" and value ~= "" then return value, "credentials" end
    end
  end
  local env = type(host.env) == "function" and host.env or os.getenv
  local keys = type(decl) == "table" and decl.env_keys or {}
  for _, name in ipairs(type(keys) == "table" and keys or {}) do
    local value = env(name)
    if type(value) == "string" and value ~= "" then return value, "env:" .. name end
  end
  if type(settings) == "table" and type(settings.read) == "function" then
    local value = settings.read("api_key")
    if type(value) == "string" and value ~= "" then return value, "settings" end
  end
  return nil, nil
end

function M.run(positionals, flags)
  local settings = need("settings")
  if type(settings) ~= "table" then
    io.stderr:write("cli.routes: settings 没加载\n")
    return 2
  end
  -- 坏设置不该让 routes 崩：这份文件坏时"当前路由"全是默认值，那正是要说的事。
  -- 以前直接 `settings.load` → 用户拿到的是 Rust 栈回溯。这里不 load，照默认值
  -- 继续打印（也是在提示"你看到的是默认值"）；文件一个字不动。
  local loaded, load_err = pcall(settings.load, host.home)
  if not loaded then
    io.stderr:write(tostring(load_err):gsub("^.-:%d+: ", ""), "\n")
    io.stderr:write("（下面的路由按内置默认值算，可能和你配的不一样）\n")
  end
  local providers = need("llm.providers")
  local catalog = need("llm.catalog")
  local route = settings.route(nil)

  local provider = trim(flags.provider or "") ~= "" and trim(flags.provider) or route.provider
  local decl = nil
  if type(providers) == "table" and provider ~= "" then
    local ok, row = pcall(providers.get, provider)
    decl = ok and type(row) == "table" and row or nil
  end
  local base_url = (decl and decl.base_url ~= "" and decl.base_url) or route.base_url or ""
  local api = (decl and decl.api) or route.api or "openai-completions"
  local key, key_from = key_of(provider, decl)
  if provider == route.provider then
    -- 当前路由的 key 以 settings.route 的结论为准（它才是真正发请求时用的那把）。
    if type(route.key) == "string" and route.key ~= "" then key, key_from = route.key, route.key_from end
    base_url = route.base_url or base_url
    api = route.api or api
  end

  print(("当前路由：provider=%s model=%s api=%s"):format(
    tostring(route.provider), tostring(route.model), tostring(route.api)))
  print(("  base_url=%s key=%s"):format(tostring(base_url),
    key and ("有（" .. tostring(key_from) .. "）") or "无"))

  if flags.refresh then
    if type(catalog) ~= "table" then
      io.stderr:write("cli.routes: llm.catalog 没加载\n")
      return 2
    end
    local items, err = catalog.refresh(host.home, {
      base_url = base_url, api = api, key = key,
      proxy = settings.read("proxy"),
    })
    if not items then
      print(("  拉 /models 失败：%s"):format(tostring(err)))
    else
      print(("  已刷新模型清单：%d 条"):format(#items))
    end
  end

  local items = type(catalog) == "table" and catalog.list(host.home, base_url) or {}
  if #items == 0 then
    print("  模型清单还没有（`ngu routes --refresh` 去拉一份）")
  else
    print(("  模型清单（%s）："):format(base_url))
    for _, item in ipairs(items) do
      local extra = {}
      if type(item.endpoints) == "table" and #item.endpoints > 0 then
        extra[#extra + 1] = table.concat(item.endpoints, ",")
      end
      if type(item.context) == "number" then
        extra[#extra + 1] = ("ctx=%d"):format(item.context)
      end
      print(("    %-46s %s"):format(tostring(item.id), table.concat(extra, " ")))
    end
  end

  if type(providers) == "table" and type(providers.list) == "function" then
    print("  已知供应商：")
    for _, id in ipairs(providers.list()) do
      local ok, row = pcall(providers.get, id)
      if ok and type(row) == "table" then
        print(("    %-10s %-16s api=%-18s %s"):format(id, tostring(row.name), tostring(row.api),
          tostring(row.base_url)))
      end
    end
  end
  return 0
end

return M
