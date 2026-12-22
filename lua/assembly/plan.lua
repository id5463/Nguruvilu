-- 清单 → 有序步骤：把 YAML 的嵌套形状压平成装载器要的一份顺序表。
--
-- 这里只做决定，不读磁盘也不起进程：读清单在 `assembly.read`，装载在
-- `loader.apply`。分开是为了让"会装什么、按什么顺序"能在装载之前就被打印出来
-- 和断言，而不是装到一半才知道。

local M = {}

-- 同一个 stage 里三种条目是平级的，可表里的键本身没有顺序。固定成
-- plugin → mcp → skill，两次运行才给出同一份计划。
local KINDS = {
  { "plugins", "plugin" },
  { "mcp", "mcp" },
  { "skills", "skill" },
  -- 包自己的 Lua。前三种形态只能往工具表和技能目录里加东西；这一种能直接顶掉
  -- 内核里的一个模块（`replaces: agent.loop`），也就是"万物可替换"的那个入口。
  { "lua", "lua" },
}

-- MCP 条目真正要启动的东西在这一组字段里，整份搬进 config 给装载器。
local MCP_FIELDS = {
  "transport", "command", "args", "env", "url", "headers",
  "timeout_ms", "via_proxy", "tools", "cwd",
}

-- 旧内核的默认值就是这两个：scope 只影响本次会话，on_failure 中止而不是跳过。
local DEFAULT_SCOPE = "session"
local DEFAULT_ON_FAILURE = "abort"

-- level 0：位置由 `where` 写成 `stages[2].plugins[1]` 这种形状，它指的是清单里的
-- 哪一条，而 Lua 的层级号只能指到 .lua 文件的第几行，作者看见了也没法改。
local function fail(where, why)
  error(("assembly.plan: %s%s"):format(where, why), 0)
end

local function text(value)
  return type(value) == "string" and value ~= ""
end

-- 条目上写的赢过 defaults，两者都没写才落到常量——defaults 是"这个包的习惯"，
-- 条目上的那一句是"这一条例外"。
local function pick(entry, defaults, key, fallback)
  local value = entry[key]
  if value == nil then
    value = defaults[key]
  end
  if value == nil then
    value = fallback
  end
  return value
end

-- `source` 只给 MCP 兜底：command + args 已经是一份完整的启动命令，非要求作者
-- 再抄一遍成 `stdio:...` 只是多一处会写错、会和真实命令对不上的地方。
local function source_of(kind, entry, where)
  if text(entry.source) then
    return entry.source
  end
  if kind == "mcp" and text(entry.command) then
    local parts = { entry.command }
    if type(entry.args) == "table" then
      for _, arg in ipairs(entry.args) do
        parts[#parts + 1] = tostring(arg)
      end
    end
    return "stdio:" .. table.concat(parts, " ")
  end
  -- 插件可以不写 source，改成在 config 里给 exe（+ args）。
  --
  -- 这条路径重要在"用脚本语言写插件"：`exe` 可以是解释器的绝对路径，`args`
  -- 是脚本。没有它，插件只能是编译好的可执行文件 —— 而写一个假的来验证协议
  -- 都得先编译一遍。
  if kind == "plugin" then
    local config = type(entry.config) == "table" and entry.config or {}
    if type(config.exe) == "string" and config.exe:match("%S") then
      return "plugin:" .. config.exe
    end
  end
  -- lua 步骤：`source` 就是那段 Lua 的路径（相对包目录）。
  if kind == "lua" and type(entry.file) == "string" and entry.file:match("%S") then
    return entry.file
  end
  fail(where, " 没有 source")
end

-- 装载器按 kind 各自读 config：插件的学堂配置原样传下去，技能的只有校验用的
-- 哈希，MCP 的则是启动参数。
local function config_of(kind, entry, where)
  if kind == "plugin" then
    local config = entry.config
    if config == nil then
      return {}
    end
    if type(config) ~= "table" then
      fail(where, " 的 config 不是表")
    end
    -- 拷贝一层：装载器往 plan 里写东西时不该改到调用方手里的清单。
    local copy = {}
    for key, value in pairs(config) do
      copy[key] = value
    end
    return copy
  end
  if kind == "skill" then
    return { sha1 = entry.sha1 }
  end
  local config = {}
  for _, field in ipairs(MCP_FIELDS) do
    if entry[field] ~= nil then
      config[field] = entry[field]
    end
  end
  return config
end

-- id 是全清单的键：`after` 靠它指认，重名就意味着指认不唯一，只能当场说清楚。
local function id_of(entry, where, seen)
  if not text(entry.id) then
    fail(where, " 没有 id")
  end
  if seen[entry.id] then
    fail(where, (" 的 id %q 与 %s 重复"):format(entry.id, seen[entry.id]))
  end
  seen[entry.id] = where
  return entry.id
end

local function collect(stage, at)
  local items = {}
  for _, pair in ipairs(KINDS) do
    local key, kind = pair[1], pair[2]
    local list = stage[key]
    if list ~= nil and type(list) ~= "table" then
      fail(at .. "." .. key, " 不是列表")
    end
    for index = 1, #(list or {}) do
      local entry = list[index]
      local where = ("%s.%s[%d]"):format(at, key, index)
      if type(entry) ~= "table" then
        fail(where, " 不是表")
      end
      items[#items + 1] = { kind = kind, entry = entry, where = where }
    end
  end
  return items
end

-- `order` 只在同一个 stage 里排序，缺省为 0；table.sort 不稳定，所以没写
-- `order` 的条目靠自己记下的声明序号保持原样。
local function sort_items(items)
  for index, item in ipairs(items) do
    item.seq = index
    item.sort = tonumber(item.entry.order) or 0
  end
  table.sort(items, function(a, b)
    if a.sort ~= b.sort then
      return a.sort < b.sort
    end
    return a.seq < b.seq
  end)
  return items
end

-- `after` / `before` 是跨条目的依赖，和 `order` 不是一回事：`order` 是同级排序，
-- 依赖是"这条不成立，那条不能装"。拓扑排一次，环就当场报错——静默按声明顺序
-- 装下去，装出来的东西和清单写的不是一回事，那种错查起来比报错贵得多。
local function respect_dependencies(steps, where)
  local by_id, order = {}, {}
  for index, step in ipairs(steps) do
    by_id[step.id] = index
    order[index] = step
  end

  local edges, indegree = {}, {}
  for index in ipairs(steps) do
    edges[index] = {}
    indegree[index] = 0
  end

  for index, step in ipairs(steps) do
    for _, dependency in ipairs(step.after or {}) do
      local other = by_id[dependency]
      if other == nil then
        fail(("%s.%s.after"):format(where, step.id), (" 依赖 %q，但清单里没有这一条")
          :format(tostring(dependency)))
      end
      edges[other][#edges[other] + 1] = index
      indegree[index] = indegree[index] + 1
    end
    for _, dependent in ipairs(step.before or {}) do
      local other = by_id[dependent]
      if other == nil then
        fail(("%s.%s.before"):format(where, step.id), (" 指向 %q，但清单里没有这一条")
          :format(tostring(dependent)))
      end
      edges[index][#edges[index] + 1] = other
      indegree[other] = indegree[other] + 1
    end
  end

  local ready = {}
  for index in ipairs(steps) do
    if indegree[index] == 0 then
      ready[#ready + 1] = index
    end
  end

  local out, seen = {}, 0
  local cursor = 1
  while cursor <= #ready do
    local index = ready[cursor]
    cursor = cursor + 1
    seen = seen + 1
    out[seen] = order[index]
    for _, next_index in ipairs(edges[index]) do
      indegree[next_index] = indegree[next_index] - 1
      if indegree[next_index] == 0 then
        ready[#ready + 1] = next_index
      end
    end
  end

  if seen < #steps then
    local stuck = {}
    for index, step in ipairs(steps) do
      if indegree[index] > 0 then
        stuck[#stuck + 1] = step.id
      end
    end
    fail(where, (" 的依赖成环：%s"):format(table.concat(stuck, ", ")))
  end
  return out
end

local function plan_stage(stage, at, defaults, seen, steps)
  local name = text(stage.name) and stage.name or at
  for _, item in ipairs(sort_items(collect(stage, at))) do
    local entry = item.entry
    steps[#steps + 1] = {
      kind = item.kind,
      id = id_of(entry, item.where, seen),
      source = source_of(item.kind, entry, item.where),
      config = config_of(item.kind, entry, item.where),
      scope = pick(entry, defaults, "scope", DEFAULT_SCOPE),
      on_failure = pick(entry, defaults, "on_failure", DEFAULT_ON_FAILURE),
      stage = name,
      -- lua 步骤要顶掉哪个模块（可选；不给就只是执行一遍）。
      replaces = entry.replaces,
      -- 源码里的插件要先用这个造出可执行文件；装载器不该再去猜。
      build = entry.build,
      -- 依赖留到整份清单展开完再排：`after` 可以指向别的 stage 里的条目。
      after = entry.after,
      before = entry.before,
    }
  end
end

--- 把清单展开成按装载顺序排好的步骤。
---
--- 步骤按 stage 的声明顺序排列，stage 内部再按 `order` 排；`stages` 缺省是空的
--- （纯外观包只有 `look.json`，清单写 `stages: []`）。
---
--- 最后再过一遍 `after` / `before`：那是跨条目的依赖，比 `order`（同级排序）强。
--- 以前 `respect_dependencies` 写好了却**没有任何调用方**，于是清单里的 `after`
--- 只是被抄进 step、完全不影响装载顺序——作者写了依赖、装出来不是那个顺序，
--- 而没有任何地方报错。成环会在这一步当场报错（见那个函数的注释）。
function M.plan(manifest)
  if type(manifest) ~= "table" then
    fail("manifest", " 必须是表")
  end
  local defaults = type(manifest.defaults) == "table" and manifest.defaults or {}
  local stages = manifest.stages or {}
  if type(stages) ~= "table" then
    fail("manifest.stages", " 不是列表")
  end

  local steps, seen = {}, {}
  for index = 1, #stages do
    local stage = stages[index]
    local at = ("stages[%d]"):format(index)
    if type(stage) ~= "table" then
      fail(at, " 不是表")
    end
    plan_stage(stage, at, defaults, seen, steps)
  end
  return respect_dependencies(steps, "stages")
end

return M
