-- 兼容层：把 Claude Code 的 .claude 目录读成内核直接能用的形状。
--
-- SKILL.md 和我们格式相同，所以技能读出来就是 `skills.scan` 的条目形状；
-- commands / agents 是 Claude 独有的提示词模板，共用同一套 frontmatter 解析，
-- 只把各自的字段名归一并保留正文。

local M = {}

local KINDS = { "skills", "commands", "agents" }

-- commands/git/commit.md 在 Claude 里叫 /git:commit；子目录也照这个拼，否则两个
-- commit.md 撞名，谁覆盖谁全看目录顺序。
local MAX_DEPTH = 3

local function trim(text) return (text:gsub("^%s*(.-)%s*$", "%1")) end
local function join(dir, name) return (dir:gsub("/+$", "")) .. "/" .. name end

-- 带冒号的值只能靠引号保住；扁平解析按第一个冒号切，所以切完再去引号。
local function unquote(value)
  local quote = value:sub(1, 1)
  if #value >= 2 and value:sub(-1) == quote and (quote == '"' or quote == "'") then
    return value:sub(2, -2)
  end
  return value
end

-- 逗号串和 YAML 列表作者两种都写；allowed-tools / tools 都靠它成清单。
-- （以前这里还写着 triggers，但 `skills` 条目不再产出 triggers —— 见 `skill_at`。
--   留着那句话会让人以为有人在按 triggers 匹配。）
-- 引号里的逗号属于值本身（`"c, d"`），先换成 \1 再切，否则会被劈成两个词。
--
-- 行内写法 `allowed-tools: [Read, "Bash(git:*)"]` 的方括号也是 YAML 语法不是值：
-- 不去掉就会得到 `[Read` 和 `Bash(git:*)]` 两个工具名 —— 模型看到的是两个根本不
-- 存在的工具（括号跟着名字走）。只有"整串被一对括号包着"才算，`Bash(git:*)` 里
-- 的圆括号是工具名的一部分，不动它。
local function words_of(value)
  local text = tostring(value or "")
  local trimmed = trim(text)
  if trimmed:sub(1, 1) == "[" and trimmed:sub(-1) == "]" then
    text = trimmed:sub(2, -2)
  end
  text = text:gsub("[\"'][^\"']*[\"']", function(run)
    return (run:gsub(",", "\1"))
  end)
  local out = {}
  for token in (text .. ","):gmatch("([^,\n]*)[,%\n]") do
    local word = unquote(trim((trim((token:gsub("\1", ","))):gsub("^%-+", ""))))
    if word ~= "" then out[#out + 1] = word end
  end
  return out
end

-- `key: value` 不够用：真实文件用 `>` 折行写长描述、用 `- 一项` 写 allowed-tools。
-- 闭合的 `---` 缺失时整份都不当 frontmatter——猜半份比不猜更坏。
local function frontmatter(text)
  local doc = (text:gsub("^\239\187\191", ""):gsub("\r\n", "\n"))
  local first = doc:find("\n", 1, true)
  if not first or trim(doc:sub(1, first - 1)) ~= "---" then
    return {}, trim(doc)
  end
  local fields, key, sep, parts, at = {}, nil, "\n", {}, first + 1
  local function flush()
    if key then fields[key] = trim(table.concat(parts, sep)) end
    key, parts = nil, {}
  end
  while at <= #doc do
    local stop = doc:find("\n", at, true)
    local line = stop and doc:sub(at, stop - 1) or doc:sub(at)
    at = stop and stop + 1 or #doc + 1
    if trim(line) == "---" then
      flush()
      return fields, trim(doc:sub(at))
    end
    -- 缩进行是上一块的续行；顶格的 `- 项` 是列表项。两者都只在上一个键还开着时才算，
    -- 否则文件末尾的正文会被吸进最后一个字段。
    local more
    if key and (line:match("^%s") or trim(line) == "") then
      more = trim((line:match("^%s*%-%s+(.*)$") or line))
    elseif key then
      more = trim(line:match("^%-%s+(.*)$") or "")
    end
    if more and more ~= "" then
      parts[#parts + 1] = unquote(more)
    else
      flush()
      local name, value = line:match("^([%w_%-%.]+):%s*(.*)$")
      if name then
        name, value = name:lower(), trim(value)
        -- `>` 折行、`|` 保留换行，`-`/`+` 只是裁剪指示符。
        sep, key = value:match("^>") and " " or "\n", name
        value = trim((value:gsub("^[>|][%-+%d]*%s*", "")))
        if value ~= "" then parts = { unquote(value) } end
      end
    end
  end
  -- 没有闭合的 `---`：整份都不算 frontmatter，猜半份会让正文从中间开始。
  return {}, trim(doc)
end

-- host.fs 没有 is_dir：列不出内容就不是目录，路径不存在同理。
local function is_dir(path) return host.fs.list(path) ~= nil end
local function entries(path) return host.fs.list(path) or {} end

-- 调用方可能给项目根，也可能直接给 .claude 本身（从设置里抄来的绝对路径）。
local function claude_dir(dir)
  local path = (dir or ""):gsub("\\", "/"):gsub("/+$", "")
  if path == "" then return nil end
  if path == ".claude" or path:match("/%.claude$") then return path end
  return path .. "/.claude"
end

-- 一个读不了的文件只丢它自己，不该让整棵树变空。
local function skill_at(dir, name)
  local path = join(join(dir, name), "SKILL.md")
  local text = host.fs.read(path)
  if not text then return nil end
  -- 正文（第二个返回值）在这里丢掉：它不是第一级清单的一部分，见下面的理由。
  local fields = frontmatter(text)
  local title = trim(fields.name or "")
  -- 技能条目的形状是 `skills.scan` 的第一级（name / description / path），加一样就
  -- 得多一份"谁按它匹配"的约定 —— 而两份技能清单（本文件和 `skills.scan`）形状不
  -- 一致时，把它们并成一张清单的调用方就得各写一条分支。
  --
  -- 所以这里**不放**两样东西，两样各自的理由：
  --   · `triggers`：没有任何下游读它。`skills.scan` 的注释里写着实测 18 个已装技能
  --     一个都没写过 triggers，那份约定从来没人遵守；能匹配的只有 description。
  --   · `body`：正文是渐进披露的第二级，留在磁盘上等模型用 `read_skill` 去读。
  --     第一级把正文带上，等于在每个回合里预支掉它。commands / agents 是另一回事
  --     —— 它们没有 `read_skill` 这一层，body 就是它们唯一的载荷，所以那两处留着。
  return {
    name = title ~= "" and title or name,
    description = trim(fields.description or ""),
    path = path,
    -- Claude 的 SKILL.md 用 `allowed-tools:` 声明这个技能能碰哪些工具。以前这里
    -- 一个字段都不读，于是"技能自带工具白名单"这条约定到了内核就没了 —— 提示词
    -- 里只说"这个技能存在"，不说它被允许做什么。字段名统一叫 `tools`（和
    -- commands / agents 同一个形状），来源容两种写法。
    --
    -- 这一样**留着**：它是数据（一张工具名的表），不是需要谁去匹配的约定；
    -- 提示词渲染只读 name/description/path，多这一个字段不会让渲染多一个字。
    tools = words_of(fields["allowed-tools"] or fields.tools),
  }
end

-- 一个读不了的文件只丢它自己，不该让整棵树变空。
local function skills(root)
  local out = {}
  for _, item in ipairs(entries(root)) do
    if item.is_dir and item.name:sub(1, 1) ~= "." then
      local skill = skill_at(root, item.name)
      if skill then out[#out + 1] = skill end
    end
  end
  table.sort(out, function(a, b) return a.name < b.name end)
  return out
end

local function markdown(dir, depth, out)
  for _, item in ipairs(entries(dir)) do
    local path = join(dir, item.name)
    if item.is_dir then
      if depth > 1 and item.name:sub(1, 1) ~= "." then
        markdown(path, depth - 1, out)
      end
    elseif item.name:match("%.md$") then
      out[#out + 1] = path
    end
  end
end

-- 文件名是命令名 / agent 的退路名；子目录按 Claude 的 `:` 拼成一段。
local function stem(root, path)
  return (path:sub(#root + 2):gsub("%.md$", ""):gsub("/", ":"))
end

local function command_at(root, path)
  local text = host.fs.read(path)
  if not text then return nil end
  local fields, body = frontmatter(text)
  -- 文件名是退路名；`argument-hint` 是给补全/参数提示用的（`/git:commit <message>`）。
  -- Claude 的 command 也可能写 `allowed-tools`（老写法）或 `tools`，两种都收。
  return {
    name = stem(root, path),
    description = trim(fields.description or ""),
    path = path,
    argument_hint = trim(fields["argument-hint"] or ""),
    tools = words_of(fields["allowed-tools"] or fields.tools),
    body = body,
  }
end

local function agent_at(root, path)
  local text = host.fs.read(path)
  if not text then return nil end
  local fields, body = frontmatter(text)
  local title = trim(fields.name or "")
  return {
    name = title ~= "" and title or stem(root, path),
    description = trim(fields.description or ""),
    path = path,
    -- agents 里工具白名单的键名是 `tools`，但作者也会照 Claude 文档写成
    -- `allowed-tools`；只读 `tools` 会把这些文件的白名单丢成全空。
    tools = words_of(fields.tools or fields["allowed-tools"]),
    model = trim(fields.model or ""),
    body = body,
  }
end

local function collect(root, at)
  local paths, out = {}, {}
  markdown(root, MAX_DEPTH, paths)
  for _, path in ipairs(paths) do
    local item = at(root, path)
    if item then out[#out + 1] = item end
  end
  table.sort(out, function(a, b) return a.name < b.name end)
  return out
end

--- 这个目录里有没有能读的东西。
function M.detect(dir)
  local root = claude_dir(dir)
  if not root or not is_dir(root) then return false end
  -- 只放 projects/ 或 backups/ 的 .claude 是编辑器缓存，三个来源一个都读不出。
  for _, kind in ipairs(KINDS) do
    if is_dir(join(root, kind)) then return true end
  end
  return false
end

--- 读三类提示词文件。
---
--- 目录不存在时返回 `nil, 原因` 而不是空表：空表和"路径写错了"在下游长得一样，
--- 而"技能明明装了却一个都没有"是最难查的那种报告。
function M.read(dir)
  local root = claude_dir(dir)
  if not root then
    return nil, "compat.claude.read: dir 必须是路径"
  end
  if not is_dir(root) then
    return nil, ("compat.claude.read: %s 不存在或不是目录"):format(root)
  end
  return {
    skills = skills(join(root, "skills")),
    commands = collect(join(root, "commands"), command_at),
    agents = collect(join(root, "agents"), agent_at),
  }
end

return M
