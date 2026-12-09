-- 注入源：这一回合该往提示词里塞哪些文本，各自该排在哪。
--
-- # 为什么一个源一个函数
--
-- 四个源的取值方式毫无共同点（settings 字段 / 磁盘任务板 / 传入的技能列表 /
-- 规则文件加触发匹配），合在一起时一个源读不到东西就会伪装成另一个源没内容。
--
-- # 为什么这里不排序、不称重
--
-- 排序、去重、按 token 裁剪在 `context.build`；本文件只声明"谁该在前面"，
-- 真裁要等所有源都到齐。

local M = {}

local DEFAULT_PRIORITY = 0
local PERSONA_PRIORITY, MISSION_PRIORITY, SKILLS_PRIORITY = 1000, 900, -100
local MISSION_ROWS, MISSION_CLIP = 5, 400
local MISSING = { objective = "（未写目标）", step = "（未设下一步）", done_when = "（未设完成判据）" }

-- 按字符截断而不是按字节：按字节会切碎中文，而任务目标常常正是中文。
local function clip(text, limit)
  local flat = text:gsub("%s+", " "):match("^%s*(.-)%s*$")
  if (utf8.len(flat) or 0) <= limit then return flat end
  return flat:sub(1, utf8.offset(flat, limit + 1) - 1) .. "…"
end

-- `host.json_decode` 还没挂上时，pcall 接住的"调用 nil"就等于"没有这份文件"。
local function read_json(path)
  local ok, value = pcall(host.json_decode, host.fs.read(path) or "null")
  return ok and type(value) == "table" and value or nil
end

local function persona(settings)
  local text = settings.persona or settings.soul
  if type(text) ~= "string" then return nil end
  return { name = "persona", text = text, priority = PERSONA_PRIORITY, exempt = true, slot = "prefix" }
end

-- 先把每条任务记录压成固定的行，后面的排版就不必再判空。
local function mission_row(name, record)
  local function field(key, fallback)
    local raw = record[key]
    return type(raw) == "string" and raw:match("%S") and clip(raw, MISSION_CLIP) or fallback
  end
  local id = record.id
  return {
    name = name, id = type(id) == "string" and id ~= "" and id or name,
    status = field("status", "?"), objective = field("objective", MISSING.objective),
    step = field("step", MISSING.step), done_when = field("done_when", MISSING.done_when),
  }
end

-- id 按时间排序（m-YYYYmmdd-HHMMSS），目录名倒序就是"最新的在前"。
-- 磁盘上没有 `missions/` 就是没装长程任务包：返回 nil 而不是报错。
local function mission_board(root)
  local board = {}
  for _, entry in ipairs(host.fs.list(root) or {}) do
    local record = entry.is_dir and read_json(root .. "/" .. entry.name .. "/mission.json")
    if record then board[#board + 1] = mission_row(entry.name, record) end
  end
  if #board == 0 then return nil end
  table.sort(board, function(a, b) return a.name > b.name end)

  local active = read_json(root .. "/active.json") or {}
  local pointer, index = active.mission or active.id, 1
  for position, row in ipairs(board) do
    if pointer and (row.id == pointer or row.name == pointer) then index = position break end
  end
  return board, index
end

local function mission_text(board, index)
  local current, listed = board[index], 1
  local lines = {
    "", "## 当前任务（长程任务包；状态在磁盘上，本回合开始时如实读取）", "",
    ("- %s [%s] %s"):format(current.id, current.status, current.objective),
    "  下一步：" .. current.step, "  完成判据：" .. current.done_when,
  }
  for position, row in ipairs(board) do
    if position ~= index and listed < MISSION_ROWS then
      listed = listed + 1
      lines[#lines + 1] = ("- %s [%s] %s"):format(row.id, row.status, row.objective)
    end
  end
  lines[#lines + 1] = ""
  lines[#lines + 1] = "任务在 running 期间不因答复结束回合：直接做下一步，做完用 mission_advance "
    .. "记录（summary + next），直到任务 done 或 blocked；不要问用户要不要继续。"
  return table.concat(lines, "\n")
end

local function mission(settings)
  local workspace = settings.workspace or settings.cwd
  if type(workspace) ~= "string" or workspace == "" then return nil end
  local board, index = mission_board(workspace:gsub("[/\\]+$", "") .. "/missions")
  if not board then return nil end
  return {
    name = "mission", text = mission_text(board, index), priority = MISSION_PRIORITY,
    exempt = true, slot = "prefix",
  }
end

-- 稳定顺序：扫描结果和 pairs 都不保证顺序，而同样的输入必须产生同样的上下文。
local function skill_line(skill)
  local line = "- " .. (skill.name or skill.id)
  local description, path = skill.description, skill.path
  if type(description) == "string" and description ~= "" then line = line .. "：" .. description end
  if type(path) == "string" and path ~= "" then line = line .. "  (" .. path .. ")" end
  return line
end

local function skills(settings)
  if settings.skills_routed or settings.bare then return nil end
  local ordered = {}
  for _, skill in ipairs(settings.skills or {}) do
    if type(skill) == "table" and (skill.name or skill.id) then ordered[#ordered + 1] = skill end
  end
  if #ordered == 0 then return nil end
  table.sort(ordered, function(a, b) return (a.name or a.id) < (b.name or b.id) end)
  local lines = { "## 技能", "技能是一份写在 `SKILL.md` 里的指令。下面是本会话可用的技能。", "", "### 可用技能" }
  for _, skill in ipairs(ordered) do lines[#lines + 1] = skill_line(skill) end
  return {
    name = "skills", text = table.concat(lines, "\n"), priority = SKILLS_PRIORITY,
    exempt = true, slot = "prefix",
  }
end

-- `settings.injections` 是路径或路径表；没写就读 $NGU_HOME 那份标准文件。多个文件
-- 叠加，后读的调参覆盖先读的；settings 是合并后的权威配置，它的调参永远压过文件——
-- 否则一个包的声明会盖掉命令行。
local function load_rules(settings)
  local declared = settings.injections
  local paths = type(declared) == "table" and declared
    or type(declared) == "string" and { declared }
    or type(host.home) == "string" and host.home ~= "" and { host.home .. "/injections.json" }
    or {}

  local rules, percent, cap = {}, nil, nil
  for _, path in ipairs(paths) do
    local data = type(path) == "string" and read_json(path)
    if data then
      percent, cap = tonumber(data.budget_percent) or percent, tonumber(data.budget_cap) or cap
      for _, entry in ipairs(data.entries or {}) do
        if type(entry) == "table" then rules[#rules + 1] = entry end
      end
    end
  end
  return rules, percent, cap
end

local function matches(rule, lower, step)
  if rule.enabled == false then return false end
  if type(rule.min_step) == "number" and (step or 1) < rule.min_step then return false end
  if rule.constant then return true end
  for _, trigger in ipairs(type(rule.triggers) == "table" and rule.triggers or {}) do
    if type(trigger) == "string" and trigger ~= "" and lower:find(trigger:lower(), 1, true) then
      return true
    end
  end
  return false
end

-- 组内只留一个：没被触发的成员本来就不在 matched 里，所以一个只有重成员被触发
-- 的组不会因为"别人赢了"而整体哑掉。权重 → order → id，全部确定，从不掷骰。
local function rule_items(rules, prompt, step)
  local lower, matched = (prompt or ""):lower(), {}
  for _, rule in ipairs(rules) do
    if matches(rule, lower, step) then matched[#matched + 1] = rule end
  end
  table.sort(matched, function(a, b)
    local ao, bo = a.order or 0, b.order or 0
    -- order 不同就必须在这里定胜负；用 and/or 串会被 id 分支翻案，比较器自相矛盾。
    if ao ~= bo then return ao > bo end
    return (a.id or "") < (b.id or "")
  end)

  local winners, items = {}, {}
  for _, rule in ipairs(matched) do
    local best = winners[rule.group]
    if rule.group ~= nil and (best == nil or (rule.group_weight or 0) > (best.group_weight or 0)) then
      winners[rule.group] = rule
    end
  end
  for _, rule in ipairs(matched) do
    if rule.group == nil or winners[rule.group] == rule then
      items[#items + 1] = {
        name = rule.id or ("rule:" .. (#items + 1)), text = rule.content or "",
        priority = rule.order or DEFAULT_PRIORITY, exempt = rule.ignore_budget == true,
        slot = rule.position == "prefix" and "prefix" or "tail",
      }
    end
  end
  return items
end

--- 收齐这一回合所有注入源。
---
--- `settings` 是合并后的设置（persona / workspace / skills / injections），`prompt`
--- 是最近一条用户输入，`step` 只用于规则的 `min_step`。返回
--- `{{name, text, priority, exempt, slot}, ...}`，另带规则文件声明的预算调参。
function M.all(settings, prompt, step)
  if type(settings) ~= "table" then
    error(("context.sources.all: settings 必须是表，收到 %s"):format(type(settings)), 2)
  end

  local items, taken = {}, {}
  -- 同名只留先到的那个：一条 id 叫 `persona` 的规则不该顶掉人格本体。
  local function take(item)
    if type(item) ~= "table" then return end
    local name, text = item.name, item.text
    if type(name) ~= "string" or type(text) ~= "string" or not text:match("%S") then return end
    if taken[name] then return end
    taken[name] = true
    item.priority = item.priority or DEFAULT_PRIORITY
    items[#items + 1] = item
  end

  take(persona(settings))
  take(mission(settings))
  take(skills(settings))
  local declared, percent, cap = load_rules(settings)
  for _, item in ipairs(rule_items(declared, prompt, step)) do take(item) end
  return items, { budget_percent = percent, budget_cap = cap }
end

return M
