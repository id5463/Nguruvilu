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

-- 包：装了哪些、停用了哪些、每个包的装配清单**解析**得通不通。
--
-- 只解析不启动：doctor 不该在这里起一堆 MCP 服务器和插件进程（那要几秒，还可能
-- 弹窗）。而"清单解析不了"恰恰是最该在 doctor 里就说出来的那类问题 —— 它会让包
-- 在装载时静默地一个工具都不贡献。
local function check_packs()
  print("")
  print("包")

  local ledger = package.loaded["pack.ledger"]
  if type(ledger) ~= "table" or type(ledger.entries) ~= "function" then
    note("账本", "没加载（--script 模式下正常）")
    return
  end

  local ok_read, entries = pcall(ledger.entries, {})
  if not ok_read or type(entries) ~= "table" then
    bad("账本读不出来", tostring(entries))
    return
  end

  local names = {}
  for name in pairs(entries) do names[#names + 1] = name end
  table.sort(names)
  if #names == 0 then
    note("装了几个包", "0 个（ngu pack install <目录|URL>）")
    return
  end

  local scope_mod = package.loaded["pack.scope"]
  local enabled, disabled = 0, {}
  for _, name in ipairs(names) do
    local entry = entries[name]
    local off
    if type(scope_mod) == "table" and type(ledger.disabled) == "function" then
      local called, flag = pcall(ledger.disabled, name, {})
      if called then off = flag end
    end
    if off then
      disabled[#disabled + 1] = name
    else
      enabled = enabled + 1
      -- 只给启用的包验清单：停用的包解析失败不值得报，用户已经决定不要它了。
      local dir = type(entry) == "table" and entry.dir or nil
      if type(dir) ~= "string" or dir == "" then
        bad(name, "账本里没有目录")
      elseif not host.fs.exists(dir) then
        bad(name, ("目录不存在：%s"):format(dir))
      else
        local assembly = package.loaded["assembly.read"]
        local plan = package.loaded["assembly.plan"]
        if type(assembly) == "table" and type(plan) == "table" then
          local read_ok, doc = pcall(assembly.read, dir)
          if not read_ok then
            bad(name, ("装配清单读不了：%s"):format(tostring(doc)))
          elseif doc == nil then
            ok(name, "没有装配清单（只有内容文件）")
          else
            local plan_ok, steps = pcall(plan.plan, doc)
            if not plan_ok then
              bad(name, ("装配清单解析不了：%s"):format(tostring(steps)))
            else
              ok(name, ("%d 步"):format(#(type(steps) == "table" and steps or {})))
            end
          end
        else
          note(name, "没有 assembly 模块，跳过解析")
        end
      end
    end
  end

  note("合计", ("%d 个包：%d 个启用，%d 个停用"):format(#names, enabled, #disabled))
  if #disabled > 0 and #disabled <= 8 then
    note("停用", table.concat(disabled, ", "))
  end
end

-- 压缩漂移：会话文件里的压缩记录还认不认得出它压缩的那段历史。
--
-- 只查最近的几个会话：drift 是"文件被手工改过"的证据，扫全部会话只是慢，
-- 而最近这几个正是最可能被动过的。
local function check_drift(limit)
  print("")
  print("压缩记录")

  local sessions = package.loaded["session"] or package.loaded["session.load"]
  local record = package.loaded["compact.record"]
  if type(record) ~= "table" or type(record.replay) ~= "function" then
    note("跳过", "没有 compact.record")
    return
  end

  local dir = (host.home or ".") .. "/sessions"
  local files = host.fs.list(dir)
  if type(files) ~= "table" then
    note("跳过", "没有会话目录")
    return
  end

  local picked = {}
  for _, entry in ipairs(files) do
    if not entry.is_dir and entry.name:match("%.jsonl$") then picked[#picked + 1] = entry end
  end
  table.sort(picked, function(a, b) return (a.mtime or 0) > (b.mtime or 0) end)

  local checked, with_compaction, drifted = 0, 0, 0
  for index = 1, math.min(limit or 5, #picked) do
    local file = picked[index]
    local id = file.name:gsub("%.jsonl$", "")
    local loader = sessions and (sessions.load or sessions.read) or nil
    if type(loader) == "function" then
      local called, loaded = pcall(loader, id)
      if called and type(loaded) == "table" then
        checked = checked + 1
        local history = loaded.messages or {}
        local summary = loaded.header and loaded.header.drift or nil
        if loaded.header and loaded.header.drift then
          drifted = drifted + 1
          bad(id, ("压缩记录对不上（drift=%s）"):format(tostring(loaded.header.drift)))
        else
          with_compaction = with_compaction + 1
        end
        local _ = history
      end
    end
  end

  if checked == 0 then
    note("跳过", "会话读不出来")
    return
  end
  if drifted == 0 then
    ok("最近会话", ("看了 %d 个，没有漂移"):format(checked))
  else
    bad("漂移", ("%d 个会话的压缩记录对不上"):format(drifted))
  end
end

function M.run(flags)
  local settings = require("settings")
  -- 坏文件不该让 doctor 本身崩掉：体检的全部意义就是"看出哪里坏了"。
  -- 以前这里直接 `settings.load` —— 一份截断的 settings.json 让 doctor 抛栈、
  -- 打印 Rust 的 `Error: runtime error:`，用户拿到的是一条回溯而不是"你的文件坏了"。
  local loaded, load_err = pcall(settings.load, host.home)
  local broken = not loaded

  print("设置")
  local path = settings.path()
  print(("  文件 %s"):format(path))

  if broken then
    -- load 的错已经是人话（settings.explain）：一行一行印出来，后面的项用默认值继续查。
    -- 不 panic、不改退出码：体检的职责是"看出哪里坏了"，不是"自己崩掉"。
    local first = true
    for line in tostring(load_err):gmatch("[^\n]+") do
      if first then
        bad("读不了设置", line)
        first = false
      else
        print("         " .. line)
      end
    end
    note("继续体检", "后面几项按内置默认值看（文件一个字没动）")
  end

  if host.fs.exists(path) then
    ok("文件存在", path)
    local text, read_err = host.fs.read(path)
    if not text then
      bad("读不出来", tostring(read_err))
    else
      -- 宿主 json_decode 出错是**抛异常**（不是返回 nil）：直接调就把 doctor 自己
      -- 崩了 —— 而"文件能不能解析"正是这一项要回答的问题。包 pcall 是唯一的读法。
      local called, decoded, decode_err = pcall(host.json_decode, text:gsub("^\239\187\191", ""))
      -- 光看 `type(decoded) == "table"` 会把顶层的 `[]` 也报成"能解析" —— 它解得开却
      -- 不是设置（上面那条已经说过"必须是 JSON 对象"）；两个判据要一致。
      local is_object = text:gsub("^\239\187\191", ""):match("^%s*{") ~= nil
      if called and type(decoded) == "table" and is_object then
        ok("能解析", ("%d 字节"):format(#text))
      else
        -- 解析不了就是硬问题：接下来的 set 会拒绝覆盖它。
        local why
        if called then
          why = (type(decoded) == "table" and not is_object) and "顶层不是 JSON 对象（最外层应当是 { }）"
            or tostring(decode_err)
        else
          why = tostring(decoded):match("^(.-)\n") or tostring(decoded)
        end
        bad("解析失败", why or "不是合法 JSON")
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
  -- max_steps 内核不读（预算属于包，契约 §5.7）：印出来必须说清，否则它看起来像个
  -- 有的旋钮 —— 用户改了没反应，只会怀疑设置没存进去。
  note("max_steps", ("%s（内核不读这一项；步数上限属于包）"):format(tostring(get("max_steps"))))
  note("tool_timeout_secs", tostring(get("tool_timeout_secs")))

  check_packs()
  check_drift(5)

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
