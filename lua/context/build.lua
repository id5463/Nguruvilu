-- 注入引擎：把这一回合要随请求发出的上下文拼成前缀和尾部。
--
-- # 人格、任务条、技能目录不计入预算，只有规则计
--
-- 前三样是会话的身份和当前工作，被预算裁掉等于换了个人或忘了在做什么；技能目录
-- 是索引，规则的预算不该连带它。只有 `injections.json` 的条目参与 `budget_used`，
-- exempt 的条目不拒绝也不计数。
--
-- # 窗口、技能、选择结果都由调用方传进来
--
-- 契约禁止 require 兄弟模块，所以这个文件只"拼"和"记账"，不"扫"也不"选"。

local M = {}

local DEFAULT_WINDOW, DEFAULT_PERCENT = 32768, 25
local MISSION_ROWS, MISSION_CLIP = 5, 400

local MISSING = { objective = "（未写目标）", step = "（未设下一步）", done_when = "（未设完成判据）" }

-- 一个汉字约一 token，用"四字符一 token"的拉丁规则会少算三到四倍，预算标着 25%
-- 却把窗口填满。区间存成首尾对，一次遍历完。
local CJK = {
  0x3400, 0x4DBF, 0x4E00, 0x9FFF, 0xF900, 0xFAFF, 0x3040, 0x30FF,
  0x3000, 0x303F, 0xAC00, 0xD7AF, 0xFF00, 0xFF60, 0x20000, 0x3FFFF,
}

local function is_cjk(code)
  for i = 1, #CJK, 2 do
    if code >= CJK[i] and code <= CJK[i + 1] then return true end
  end
  return false
end

-- 以四分之一 token 为单位做整数运算，最后向上取整；空串也至少算 1。
local function estimate_tokens(text)
  local quarters = 0
  for _, code in utf8.codes(text) do
    quarters = quarters + (code < 128 and 1 or (is_cjk(code) and 4 or 2))
  end
  return math.max(1, math.floor((quarters + 3) / 4))
end

-- 按字符截断而不是按字节：按字节会切碎中文，而任务目标常常正是中文。
local function clip(text, limit)
  local flat = text:gsub("%s+", " "):match("^%s*(.-)%s*$")
  if (utf8.len(flat) or 0) <= limit then return flat end
  return flat:sub(1, utf8.offset(flat, limit + 1) - 1) .. "…"
end

-- host.json_decode 还没接上时 pcall 会接住"调用了 nil"，当作"没有这份文件"。
local function read_json(path)
  local ok, value = pcall(host.json_decode, host.fs.read(path) or "null")
  return ok and type(value) == "table" and value or nil
end

-- 先把每条任务记录压成固定的行，后面的排版和匹配就都不必再判空。
local function mission_row(name, record)
  local function field(key, fallback)
    local raw = record[key]
    if type(raw) == "string" and raw:match("%S") then return clip(raw, MISSION_CLIP) end
    return fallback
  end
  local id = record.id
  return {
    name = name, id = type(id) == "string" and id ~= "" and id or name,
    status = field("status", "?"), objective = field("objective", MISSING.objective),
    step = field("step", MISSING.step), done_when = field("done_when", MISSING.done_when),
  }
end

-- 磁盘上没有 `missions/` 就是没装长程任务包，返回 nil 而不是报错。
local function mission_text(settings)
  local workspace = settings.workspace or settings.cwd
  if type(workspace) ~= "string" or workspace == "" then return nil end
  local root = workspace:gsub("[/\\]+$", "") .. "/missions"
  local board = {}
  for _, entry in ipairs(host.fs.list(root) or {}) do
    local record = entry.is_dir and read_json(root .. "/" .. entry.name .. "/mission.json")
    if record then board[#board + 1] = mission_row(entry.name, record) end
  end
  if #board == 0 then return nil end
  -- id 按时间排序（m-YYYYmmdd-HHMMSS），目录名倒序就是"最新的在前"。
  table.sort(board, function(a, b) return a.name > b.name end)

  local active = read_json(root .. "/active.json") or {}
  local pointer, index = active.mission or active.id, 1
  for position, row in ipairs(board) do
    if pointer and (row.id == pointer or row.name == pointer) then index = position break end
  end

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

-- 稳定顺序：扫描结果和 pairs 都不保证顺序，而同样的输入必须产生同样的上下文。
local function skills_text(skills)
  local ordered = {}
  for _, skill in ipairs(skills or {}) do
    if type(skill) == "table" and (skill.name or skill.id) then ordered[#ordered + 1] = skill end
  end
  if #ordered == 0 then return nil end
  table.sort(ordered, function(a, b) return (a.name or a.id) < (b.name or b.id) end)

  local lines = {
    "## 技能", "技能是一份写在 `SKILL.md` 里的指令。下面是本会话可用的技能。", "", "### 可用技能",
  }
  for _, skill in ipairs(ordered) do
    local line, description, path = "- " .. (skill.name or skill.id), skill.description, skill.path
    if type(description) == "string" and description ~= "" then line = line .. "：" .. description end
    if type(path) == "string" and path ~= "" then line = line .. "  (" .. path .. ")" end
    lines[#lines + 1] = line
  end
  return table.concat(lines, "\n")
end

-- 规则来源：`settings.injections` 是路径或路径表；没写就读 $NGU_HOME 那份标准文件。
-- 多个文件叠加，后读的调参（预算、上限）覆盖先读的。settings 是合并后的权威配置，
-- 它带的调参永远压过文件——否则一个包的声明会盖掉命令行。
local function load_rules(settings)
  local declared = settings.injections
  local paths = type(declared) == "table" and declared or type(declared) == "string" and { declared } or {}
  if #paths == 0 and type(host.home) == "string" and host.home ~= "" then
    paths = { host.home .. "/injections.json" }
  end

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

-- 组内只留一个：没被触发的成员本来就不在 matched 里，所以一个只有重成员被触发的
-- 组不会因为"别人赢了"而整体哑掉。权重 → order → id，全部确定，从不掷骰。
local function rule_items(rules, prompt, step)
  local lower, matched = (prompt or ""):lower(), {}
  for _, rule in ipairs(rules) do
    if matches(rule, lower, step) then matched[#matched + 1] = rule end
  end
  table.sort(matched, function(a, b)
    local ao, bo = a.order or 0, b.order or 0
    return ao ~= bo and ao > bo or (a.id or "") < (b.id or "")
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
        order = rule.order or 0, exempt = rule.ignore_budget == true,
        slot = rule.position == "prefix" and "prefix" or "tail",
      }
    end
  end
  return items
end

-- 百分比夹到 100，否则预算会高过窗口；上限为 0 时抬到 1，否则每条都无声拒绝。
local function budget_tokens(settings, percent, cap)
  local window = tonumber(settings.context_window or settings.window) or DEFAULT_WINDOW
  local share = math.min(settings.budget_percent or percent or DEFAULT_PERCENT, 100)
  local budget = math.floor(window * share / 100)
  local ceiling = settings.budget_cap or cap
  return type(ceiling) == "number" and math.min(budget, math.max(1, ceiling)) or budget
end

local function allocate(items, budget)
  local used, kept = 0, {}
  for _, item in ipairs(items) do
    local cost = estimate_tokens(item.text)
    if item.exempt or used + cost <= budget then
      used = used + (item.exempt and 0 or cost)
      kept[#kept + 1] = item
    end
  end
  return kept, used
end

--- 拼出这一回合的注入。
---
--- `opts.settings` 是合并后的设置（persona / workspace / context_window / skills），
--- `opts.prompt` 是最近一条用户输入，`opts.step` 是本回合第几步，`opts.skills` 是已
--- 扫描并选择的技能。返回 `{prefix, tail, activated, budget_used}`。
function M.build(opts)
  if type(opts) ~= "table" then
    error("context.build: 需要一个表 { settings, prompt, step }", 2)
  end
  local settings = opts.settings or {}
  local items, taken = {}, {}

  local function push(name, text, order, exempt, slot)
    if type(text) ~= "string" or not text:match("%S") or taken[name] then return end
    taken[name] = true
    items[#items + 1] = { name = name, text = text, order = order, exempt = exempt, slot = slot }
  end

  push("persona", settings.persona or settings.soul, 1000, true, "prefix")
  push("mission", mission_text(settings), 900, true, "prefix")
  if not (settings.skills_routed or settings.bare) then
    push("skills", skills_text(opts.skills or settings.skills), -100, true, "prefix")
  end

  local rules, percent, cap = load_rules(settings)
  for _, item in ipairs(rule_items(rules, opts.prompt, opts.step)) do
    push(item.name, item.text, item.order, item.exempt, item.slot)
  end

  table.sort(items, function(a, b)
    return a.order ~= b.order and a.order > b.order or a.order == b.order and a.name < b.name
  end)

  local kept, used = allocate(items, budget_tokens(settings, percent, cap))
  local prefix, tail, activated = {}, {}, {}
  for _, item in ipairs(kept) do
    activated[#activated + 1] = item.name
    if item.slot == "tail" then tail[#tail + 1] = item.text else prefix[#prefix + 1] = item.text end
  end
  return { prefix = prefix, tail = tail, activated = activated, budget_used = used }
end

return M
