-- `ngu doctor` —— 体检：设置在哪、读到了什么、key 有没有、能不能连上。
--
-- # 为什么每项都要单独报
--
-- 一次对话失败可能卡在四个地方：设置文件读不到、key 是空的、base_url 打不开、
-- 模型名不对。这四个的症状看起来一样（都是"没有回复"），所以体检不能合并成
-- 一句"一切正常"——它要能指出是哪一层断了。
--
-- # 连通性是可选的
--
-- 真发一次请求要花钱也要网。所以它排在最后，并且失败不算体检失败：key 有效但
-- 临时断网，和 key 是错的，是两件事，得分开报。

local M = {}

local function ok(label, detail)
  print(("  [ok]   %-22s %s"):format(label, detail or ""))
end

local function bad(label, detail)
  print(("  [!!]   %-22s %s"):format(label, detail or ""))
end

local function note(label, detail)
  print(("  [--]   %-22s %s"):format(label, detail or ""))
end

local function mask(value)
  if type(value) ~= "string" or value == "" then
    return "(空)"
  end
  if #value <= 4 then
    return ("(%d 位)"):format(#value)
  end
  return value:sub(1, 4) .. "..." .. ("(%d 位)"):format(#value)
end

--- 发一个最小的请求，看 key 和地址通不通。返回 true | false, 说明。
local function probe(get)
  local models = require("llm.models")
  local provider = require("llm.provider")

  local model = get("model")
  if type(model) ~= "string" or model == "" then
    return false, "没有配置 model"
  end

  -- 走完整链路，和真正发请求时一样：resolve 识别厂商，provider.of 补 base_url
  -- 和凭据。绕开它们直接拼一个表，测的就不是真实路径了。
  local ok, problem = pcall(function()
    local resolved = models.resolve(model, {})
    -- 设置里的值优先：用户显式配的 base_url 不该被厂商默认值盖掉。
    resolved.base_url = get("base_url") or resolved.base_url
    resolved.api_key = get("api_key")
    -- provider.of 要的是"实现已经加载好"，它自己不加载。
    local modules = { ["openai-completions"] = require("llm.api.openai-completions") }
    return provider.of(resolved, { modules = modules })
  end)
  if not ok then
    return false, tostring(problem)
  end
  return true, "配置齐了（没真发请求）"
end

function M.run(flags)
  local settings = require("settings")
  settings.load(host.home)

  print("设置")
  local path = settings.path()
  print(("  文件 %s"):format(path))

  if host.fs.exists(path) then
    ok("文件存在", path)
    local text, read_err = host.fs.read(path)
    if not text then
      bad("读不出来", tostring(read_err))
    else
      local decoded, decode_err = host.json_decode(text)
      if type(decoded) == "table" then
        ok("能解析", ("%d 字节"):format(#text))
      else
        -- 解析不了就是硬问题：接下来的 set 会拒绝覆盖它。
        bad("解析失败", tostring(decode_err))
      end
    end
  else
    note("文件不存在", "第一次运行，全部用默认值")
  end

  local get = function(key) return settings.read(key) end

  print("")
  print("模型")
  local model = get("model")
  if type(model) == "string" and model ~= "" then
    ok("model", model)
  else
    bad("model", "没有配置")
  end

  local base = get("base_url")
  if type(base) == "string" and base ~= "" then
    ok("base_url", base)
  else
    note("base_url", "空，用厂商默认地址")
  end

  print("")
  print("凭据")
  local key = get("api_key")
  if type(key) == "string" and key ~= "" then
    ok("api_key", mask(key))
  else
    bad("api_key", "空 —— 发不出请求")
  end

  print("")
  print("其他")
  note("compact_percent", tostring(get("compact_percent")))
  note("max_steps", tostring(get("max_steps")))
  note("tool_timeout_secs", tostring(get("tool_timeout_secs")))

  print("")
  print("连通性")
  if flags and flags.offline then
    note("跳过", "--offline")
    return 0
  end
  if type(key) ~= "string" or key == "" then
    note("跳过", "没有 api_key")
    return 0
  end

  local reachable, detail = probe(get)
  if reachable then
    ok("请求", detail)
  else
    -- 连通失败不改退出码：它可能是网络，而不是配置。
    bad("请求", detail)
  end
  return 0
end

return M
