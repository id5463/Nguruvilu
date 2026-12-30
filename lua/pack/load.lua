-- 把"装着的包"变成"跑着的东西"：MCP 服务器、插件进程、技能目录，以及它们
-- 贡献的工具。
--
-- # 为什么需要这一层
--
-- 内核里 `assembly.read` / `assembly.plan` / `loader.apply` / `mcp.client` /
-- `mcp.tools` / `plugin.register` 全都写好了，**但它们之间没有接线**：实测
-- `loader.apply` 的调用方是 0，于是装了 26 个包，模型的工具表里一个包贡献的
-- 工具都没有，而没有任何地方报错。这个文件就是那根线。
--
-- # 为什么先看 assembly.yaml，再看 mcp.json
--
-- 两种包都存在于这台机器上：老的只写 `ngu.index.json` + `mcp.json`，新的写
-- `assembly.yaml` 声明"按什么顺序装什么"。两者都读会让同一个服务器被起两遍
-- （`mcp.client.start` 撞上"已经在跑"）。所以：有装配清单就以它为准，它连
-- mcp 带插件带技能一起管；没有才退回清单里的 `mcp` 字段。
--
-- # 为什么起不来要说出来
--
-- 静默跳过是包装系统里最贵的失败：用户装了包、看到"已装"，然后发现模型根本
-- 不知道有这个工具，却没有任何地方报错。每台失败的服务器都留一行可读原因。

local M = {}

-- 包集合的代际号。
--
-- # 为什么要一个数字而不是"每次都比账本"
--
-- 对话循环每发一次请求前都要问"包变了吗"，而比账本要把 26 个包的目录 stat 一遍。
-- 代际号是内存里的一个整数：变了才重算工具表和系统提示词，没变就是一次比较。
-- 谁改了包（工具、界面、包自己）谁 bump；读的一侧只认这个数。
local generation = 1

-- 跨进程也要看见：包启停现在由入口进程（空闲、立刻 drain）落盘，真正跑回合的
-- worker 是另一个进程，它的 generation 是进程内变量。只比内存数的话，入口写盘后
-- worker 永远不知道工具表要重算。所以再加一份 home 下的 rev 文件：谁 bump 谁 +1，
-- 读的一侧每次把内存数和文件数相加 —— 任一方变了都算变。
local function revision_path()
  return (host.home or ".") .. "/packs.rev"
end

local function read_revision()
  if type(host.fs) ~= "table" or type(host.fs.read) ~= "function" then return 0 end
  local text = host.fs.read(revision_path())
  return tonumber(type(text) == "string" and text:match("%d+") or "") or 0
end

--- 当前的代际号（内存 + home 下 rev 文件）。
function M.generation() return generation + read_revision() end

--- 说"包集合变了"。下一次请求之前会重算工具表和系统提示词。
function M.bump()
  generation = generation + 1
  if type(host.fs) == "table" and type(host.fs.write) == "function" then
    local next_rev = read_revision() + 1
    pcall(host.fs.write, revision_path(), tostring(next_rev))
  end
  return generation + read_revision()
end

-- MCP 服务器的工具要挂到工具表上，而工具表每个回合重建一次（`cli.main`），
-- 所以"接了一次"这件事不能记在本模块里 —— 那样第二次建表就少一批工具。
-- 记账本、不记开关：账本是"装了什么"的唯一事实。

local function dep(name, deps)
  if type(deps) == "table" and deps[name] ~= nil then return deps[name] end
  return package.loaded[name]
end

local function need(name, deps, what)
  local module = dep(name, deps)
  if type(module) ~= "table" then
    return nil, ("packs.load: 缺 %s（%s）"):format(name, what or "没加载")
  end
  return module
end

local function why(error)
  return (tostring(error):gsub("%s+$", ""))
end

-- 一个包此刻算不算"要装"。停用是用户明确说的"不要它了"，装载器必须尊重：
-- 停用了还起起来，用户看到的和标记说的正好相反。
local function wanted(ledger, scope, name, entry, session)
  if type(name) ~= "string" or name == "" then return nil, "包名不是字符串" end
  local dir = entry.dir
  if type(dir) ~= "string" or dir == "" then return nil, "账本里没有目录" end
  local ok, off = pcall(ledger.disabled, name, { session = session })
  if ok and off then return nil, "已停用（.ngu-disabled）" end
  if not host.fs.exists(dir) then return nil, ("目录不存在：%s"):format(dir) end
  return dir
end

-- 把一台服务器现在有的工具注册进 registry。
--
-- `mcp.tools.tools` 返回的是**已经带前缀**的名字（`mcp__<id>__<tool>`），字段叫
-- `schema` 而不是 `inputSchema`；照 `inputSchema` 取会得到 nil，于是每个工具都以
-- 空 schema 注册、模型传不进参数 —— 装上跟没装一样，而且不报错。
local function attach(registry, tools_module, id)
  local list, err = tools_module.tools(id)
  if not list then return nil, why(err) end

  local count = 0
  for _, tool in ipairs(list) do
    if type(tool.name) == "string" and tool.name ~= "" then
      local name = tool.name
      registry.register({
        name = name,
        description = type(tool.description) == "string" and tool.description or "",
        schema = type(tool.schema) == "table" and tool.schema or nil,
        owner = "mcp:" .. id,
        handler = function(args) return tools_module.call(id, name, args) end,
      })
      count = count + 1
    end
  end
  return count
end

-- 进程插件声明的工具。
--
-- MCP 那条链路有 `mcp.tools` 负责"列出来 + 转调"，进程插件没有对应的模块 —— 它
-- 的 `describe` 已经在起插件时拿到了（`plugin.protocol` 的 entry.tools），只是
-- **从来没有人把它注册进工具表**。实测后果：包显示"起得来"，工具却是 0 个，模型
-- 手上根本没有它，而且不报错。
--
-- 这里补上这一段：从正在跑的 entry 里取 tools，逐个注册，owner 记 `plugin:<id>`，
-- 这样卸载时 `loader.revoke` 能整批撤掉。
local function attach_plugin(registry, protocol, id)
  local entry = type(protocol.entry) == "function" and protocol.entry(id) or nil
  if type(entry) ~= "table" then return nil, ("插件 %q 没在跑"):format(tostring(id)) end

  local count = 0
  for _, tool in ipairs(type(entry.tools) == "table" and entry.tools or {}) do
    local name = type(tool) == "table" and tool.name or nil
    if type(name) == "string" and name ~= "" then
      registry.register({
        name = name,
        description = type(tool.description) == "string" and tool.description or "",
        schema = type(tool.schema) == "table" and tool.schema or nil,
        -- 插件工具的名字就是它自己声明的名字（MCP 那边才加 mcp__ 前缀）：
        -- 插件作者写 fake_hello，模型看到的就该是 fake_hello。
        owner = "plugin:" .. tostring(id),
        -- 插件工具可能跑很久（浏览器等待、深搜、起子代理）。settings 里一直有
        -- `plugin_timeout_secs`（默认 600），但以前没人把它传给 protocol.call —— 于是
        -- 落到默认 5 秒：5 秒一到就报"没有回答"，而插件其实还在干活。
        --
        -- # 0 是什么意思
        --
        -- 和 settings 里其它 `*_secs` 一个约定（`subagent_wall_secs` 的 `> 0` 才生效、
        -- `llm_retry_times` 的 0 = 不重试）：**0 = 不设上限**。这个值不能原样交给
        -- `plugin.protocol.call` —— 它内部是 `deadline = now + (timeout or 5) * 1000`，
        -- 0 在 Lua 里是真值，于是 deadline 就是"现在"，调用当场超时并报"0 秒内没有
        -- 回答"，看起来像插件坏了。所以 0 在这里换成一个"够久"的整秒数（约 24.8 天）
        -- 递过去。真正的修法在 `plugin.protocol`（它该把 0 当无上限）——那一侧由
        -- lua-skills-plugin 改；这里先保证**调用方**不会把"无上限"翻成"立刻超时"。
        --
        -- 读不到设置（没装 settings 模块的探针）时用 600 而不是留 nil：留 nil 会让
        -- protocol 掉回它自己的 5 秒默认，和 settings 里写着的默认值不一致。
        handler = function(args)
          local NO_LIMIT_SECS = 2147483
          local FALLBACK_SECS = 600
          local store = package.loaded["settings"]
          local timeout = FALLBACK_SECS
          if type(store) == "table" and type(store.read) == "function" then
            local ok, value = pcall(store.read, "plugin_timeout_secs")
            local seconds = ok and tonumber(value) or nil
            if seconds == nil then
              timeout = FALLBACK_SECS
            elseif seconds <= 0 then
              timeout = NO_LIMIT_SECS
            else
              timeout = math.floor(seconds)
            end
          end
          return protocol.call(id, name, args, timeout)
        end,
      })
      count = count + 1
    end
  end
  return count
end

-- 清单里的 `command` / `args` → `mcp.client.start` 要的形状。
--
-- args 必须是**表**：客户端内部用 `ipairs` 遍历它，传字符串会当场抛错。cwd 必须
-- 是包目录：清单里写的是 `node bin/x.mjs` 这种相对路径，而进程的工作目录是用户的
-- 工作区，两者本来不是同一个地方。
local function spec_of(server, dir)
  local id = server.id
  if type(id) ~= "string" or id == "" then return nil, "没有 id" end
  local transport = server.transport
  if transport ~= nil and transport ~= "" and transport ~= "stdio" then
    return nil, ("transport %q 还没实现，目前只有 stdio"):format(tostring(transport))
  end
  local command = server.command
  if type(command) ~= "string" or command == "" then
    -- 只写了 `stdio:cmd args` 的老包：拆一次。
    local source = server.source
    if type(source) == "string" and source ~= "" then
      local rest = source:gsub("^stdio:", "")
      command = rest:match("^(%S+)")
      local tail = rest:match("^%S+%s+(.*)$")
      return {
        id = id,
        command = command,
        args = tail and (function()
          local out = {}
          for word in tail:gmatch("%S+") do out[#out + 1] = word end
          return out
        end)() or nil,
        cwd = dir,
      }
    end
    return nil, "没有 command"
  end
  local args = {}
  for _, value in ipairs(type(server.args) == "table" and server.args or {}) do
    args[#args + 1] = tostring(value)
  end
  return { id = id, command = command, args = #args > 0 and args or nil, env = server.env, cwd = dir }
end

-- 一个包：装配清单优先，否则退回清单里的 mcp 字段。
local function one(registry, deps, name, dir, session, report)
  local assembly, plan, loader
  assembly = dep("assembly.read", deps)
  plan = dep("assembly.plan", deps)
  loader = dep("loader.apply", deps)

  local started = {}
  -- 和 started 平行的第二条清单：装上的**进程插件** id。它们不走 mcp.tools，
  -- 工具直接从 plugin.protocol 的 entry 里取，所以得单独报回去。
  local plugins = {}
  if type(assembly) == "table" and type(plan) == "table" and type(loader) == "table" then
    local ok_read, manifest = pcall(assembly.read, dir)
    if ok_read and type(manifest) == "table" then
      local ok_plan, steps = pcall(plan.plan, manifest)
      if ok_plan and type(steps) == "table" then
        -- 已经起着的服务器不再 start 第二遍：服务器的生命周期是进程级的，而工具表
        -- 每个回合重建，两者不是一个节奏。但它们的 id 仍要报进 `started`，否则
        -- 这一回合就少了它们的工具。
        local client = dep("mcp.client", deps)
        if type(client) == "table" and type(client.running) == "function" then
          local keep = {}
          for _, step in ipairs(steps) do
            if step.kind == "mcp" and client.running(step.id) then
              started[#started + 1] = step.id
            else
              keep[#keep + 1] = step
            end
          end
          steps = keep
        end
        -- 哪几步是 mcp：只有它们才该去列工具。技能步骤的 id 不是服务器 id，
        -- 拿它去问 tools/list 只会得到一句"没有这个服务器"。
        local mcp_steps = {}
        local plugin_steps = {}
        for _, step in ipairs(steps) do
          if step.kind == "mcp" then mcp_steps[step.id] = true end
          if step.kind == "plugin" then plugin_steps[step.id] = true end
        end

        local ok_apply, rows = pcall(loader.apply, {
          steps = steps, pack = name, pack_dir = dir, session = session, deps = deps,
          -- 没有会话 id（命令行 -p 还没建会话）时，记账落全局层：装配这件事本来
          -- 就不依赖会话，而"装上了但没记上账"每轮报一次等于没报。
          defaults = session == nil and { scope = "global" } or nil,
        })
        if not ok_apply then
          report.failed[#report.failed + 1] = { id = name, why = "装配失败：" .. why(rows) }
        else
          for _, row in ipairs(type(rows) == "table" and rows or {}) do
            if row.ok and mcp_steps[row.id] then started[#started + 1] = row.id end
            -- 插件工具的注册和 MCP 不一样：它们不经过 mcp.tools，所以在这里
            -- 一次挂完（row.ok 说明 describe 已经应答过，entry.tools 是现成的）。
            if row.ok and plugin_steps[row.id] then
              plugins[#plugins + 1] = row.id
            end
            if not row.ok and not row.skipped then
              report.failed[#report.failed + 1] = { id = row.id or name, why = tostring(row.error) }
            end
          end
        end
      elseif not ok_plan then
        report.failed[#report.failed + 1] = { id = name, why = "装配清单看不懂：" .. why(steps) }
      end
      if not ok_read then
        report.failed[#report.failed + 1] = { id = name, why = "读不了装配清单：" .. why(manifest) }
      end
    end
  end

  if #started > 0 then
    return started, plugins
  end

  -- 没有装配清单：退回清单自己点名的 mcp 文件。
  local content = dep("pack.content", deps)
  local client = dep("mcp.client", deps)
  if type(content) ~= "table" or type(client) ~= "table" then
    return started, plugins
  end
  local ok, loaded = pcall(content.apply, { pack = dir, dir = dir, session = { id = session } })
  if not ok then
    report.failed[#report.failed + 1] = { id = name, why = "读不了包内容：" .. why(loaded) }
    return started, plugins
  end
  for _, server in ipairs(type(loaded) == "table" and type(loaded.mcp) == "table"
    and type(loaded.mcp.servers) == "table" and loaded.mcp.servers or {}) do
    local spec, bad = spec_of(server, dir)
    if not spec then
      report.failed[#report.failed + 1] = { id = tostring(server.id or name), why = tostring(bad) }
    elseif type(client.running) == "function" and client.running(spec.id) then
      started[#started + 1] = spec.id
    else
      local got, err = client.start(spec)
      if not got then
        report.failed[#report.failed + 1] = { id = spec.id, why = why(err) }
      else
        started[#started + 1] = spec.id
      end
    end
  end
  return started, plugins
end

--- 把这段对话看得见的、没停用的包装起来。返回 `{packs, mcp, tools, failed}`。
---
--- `opts.registry` 是工具表（缺省取 `package.loaded["tools"]`）；`opts.session`
--- 是这段对话的 id；`opts.only` 是"只装这几个包"（`--packs a,b`）。
--- **从不抛错**：一个包坏掉不该让整段对话打不开，但每一处失败都要留在报告里。
function M.load(opts)
  opts = type(opts) == "table" and opts or {}
  local deps = type(opts.deps) == "table" and opts.deps or {}
  local report = { packs = {}, mcp = {}, tools = 0, failed = {} }

  local registry = opts.registry or package.loaded["tools"]
  if type(registry) ~= "table" or type(registry.register) ~= "function" then
    report.failed[#report.failed + 1] = { id = "(工具表)", why = "没有工具表，包贡献的工具无处可挂" }
    return report
  end

  local ledger, ledger_err = need("pack.ledger", deps, "不知道装了什么")
  if not ledger then
    report.failed[#report.failed + 1] = { id = "(账本)", why = ledger_err }
    return report
  end
  local tools_module = need("mcp.tools", deps, "列不了 MCP 工具")
  if not tools_module then
    report.failed[#report.failed + 1] = { id = "(mcp.tools)", why = "没加载" }
    return report
  end

  -- 会话自己的装载集：sessions/<id>/settings.json 里的 packs 数组。
  --
  -- 这就是"技能不该全局可见"的落点：一个对话没点名，就按全局的来（只有停用的
  -- 被排掉）；点了名，就只有那几个包活着，它的技能、MCP、工具都只在这几个包里。
  local only = type(opts.only) == "table" and opts.only or nil
  if only == nil and type(opts.session) == "string" and opts.session ~= "" then
    local store = package.loaded["settings"]
    if type(store) == "table" and type(store.session_overlay) == "function" then
      local ok, overlay = pcall(store.session_overlay, opts.session)
      if ok and type(overlay) == "table" and type(overlay.packs) == "table" then
        only = overlay.packs
        report.session_packs = only
      end
    end
  end
  local allowed = nil
  if only then
    allowed = {}
    for _, name in ipairs(only) do allowed[tostring(name)] = true end
  end

  -- pcall 只收两个值的话，entries 返回的**错误文本**会被丢掉（外面看到的是
  -- "(账本) 起不来：nil"，等于没说）。这里把三个值都收下。
  local ok_entries, entries, entries_err = pcall(ledger.entries, { session = opts.session })
  if not ok_entries or type(entries) ~= "table" then
    report.failed[#report.failed + 1] = { id = "(账本)", why = why(entries_err or entries) }
    return report
  end

  -- 名字排序：两次运行给同样的报告，报告才会被读。
  local names = {}
  for name in pairs(entries) do names[#names + 1] = name end
  table.sort(names)

  for _, name in ipairs(names) do
    if allowed == nil or allowed[name] then
      local dir, bad = wanted(ledger, deps["pack.scope"] or package.loaded["pack.scope"],
        name, entries[name], opts.session)
      if not dir then
        if bad ~= "已停用（.ngu-disabled）" then
          report.failed[#report.failed + 1] = { id = name, why = tostring(bad) }
        else
          report.failed[#report.failed + 1] = { id = name, why = bad, skipped = true }
        end
      else
        local started, plugins = one(registry, deps, name, dir, opts.session, report)
        report.packs[#report.packs + 1] = name
        for _, id in ipairs(started) do
          report.mcp[#report.mcp + 1] = id
          local count, err = attach(registry, tools_module, id)
          if not count then
            report.failed[#report.failed + 1] = { id = id, why = tostring(err) }
          else
            report.tools = report.tools + count
          end
        end
        -- 进程插件的工具：不走 mcp.tools，直接问 plugin.protocol 要。
        local protocol = package.loaded["plugin.protocol"]
        for _, id in ipairs(plugins or {}) do
          if type(protocol) ~= "table" then
            report.failed[#report.failed + 1] = { id = id, why = "没有 plugin.protocol" }
          else
            local count, err = attach_plugin(registry, protocol, id)
            if not count then
              report.failed[#report.failed + 1] = { id = id, why = tostring(err) }
            else
              report.tools = report.tools + count
            end
          end
        end
      end
    end
  end

  return report
end

--- 把一次 load 的结果说成几行字，给终端看。
---
--- 跳过的包不打印：停用是用户的既有状态，每个回合都念一遍 15 行就没人读这份输出了。
--- 想看见它们用 `pack` 工具的 `list`，那里有完整清单和停用标记。
function M.summary(report)
  local lines = {}
  if type(report) ~= "table" then return lines end
  if #(report.packs or {}) > 0 then
    lines[#lines + 1] = ("[packs] %d 个包，%d 台 MCP，%d 个工具")
      :format(#report.packs, #(report.mcp or {}), report.tools or 0)
  end
  for _, one in ipairs(report.failed or {}) do
    if not one.skipped then
      lines[#lines + 1] = ("[packs] %s 起不来：%s"):format(one.id, one.why)
    end
  end
  return lines
end

return M
