-- 扫 SKILL.md：把磁盘上的技能目录读成一张清单 {name, description, path}。
--
-- # 为什么只有三样
--
-- 这三样就是 Codex 渐进披露的第一级：判定用不用某个技能只看 name 和 description，
-- 正文留在磁盘上等模型自己读。多解析一个字段，就要多一份"谁按它匹配"的约定，而
-- 实测 18 个已装技能里没有一个写过 triggers —— 那份约定从来没有人遵守。
--
-- 扫描廉价且幂等，所以热重载就是不缓存、每次重读。

local M = {}

-- 真实布局最深是 packs/<包>/skills/<技能>/SKILL.md；上限只为防呆。
local MAX_DEPTH = 4

-- 这些目录里不会有技能，却能塞下几万个条目（node_modules 是常客）。
local SKIP = {}
for name in (".git .hg .svn node_modules target __pycache__"):gmatch("%S+") do
  SKIP[name] = true
end

local function trim(t) return (t:gsub("^%s+", ""):gsub("%s+$", "")) end
local function slash(p) return (p:gsub("\\", "/")) end
local function base(p) return slash(p):gsub("/+$", ""):match("([^/]+)$") or p end

-- 带冒号的值只能靠引号保住，而扁平解析器按第一个冒号切，所以切完再去引号。
local function unquote(v)
  local q = v:sub(1, 1)
  if #v >= 2 and v:sub(-1) == q and (q == '"' or q == "'") then
    return v:sub(2, -2)
  end
  return v
end

local function lines_of(text)
  local lines = {}
  -- 先去掉 BOM，否则首行的 `---` 匹配不上，整份 frontmatter 会被当成正文。
  for line in ((text:gsub("^\239\187\191", ""):gsub("\r\n", "\n")) .. "\n"):gmatch("(.-)\n") do
    lines[#lines + 1] = line
  end
  return lines
end

-- 扁平 `key: value` 不够用：真实技能用块标量（`>` 折行、`|` 保留）写长描述。
-- 不认这两种，ticket-protocol 那种描述就会变成三个字的 `>-`。
local function frontmatter(text)
  local lines = lines_of(text)
  if not lines[1] or not lines[1]:match("^%-%-%-%s*$") then
    return {}
  end
  local fields, parts, key, sep = {}, {}, nil, "\n"
  local function flush()
    if key then
      fields[key] = unquote(trim(table.concat(parts, sep)))
    end
  end
  for index = 2, #lines do
    local line = lines[index]
    if line:match("^%-%-%-%s*$") then
      flush()
      return fields
    end
    local k, v = line:match("^([%w_%-]+):%s*(.*)$")
    if k then
      flush()
      key = k:lower()
      -- `>` `|-` `|+` 只是指示符，值在下面缩进的行里。
      sep = v:match("^>") and " " or "\n"
      v = trim((v:gsub("^[>|][-+%d]*%s*", "")))
      parts = v ~= "" and { unquote(v) } or {}
    elseif key then
      local more = line:match("^%s*%-%s+(.-)%s*$") or line:match("^%s+(.-)%s*$")
      if more and trim(more) ~= "" then
        parts[#parts + 1] = unquote(trim(more))
      end
    end
  end
  -- 闭合的 `---` 缺失：宁可当"没有 frontmatter"，也不猜半份。
  return {}
end

local function entry(text, path, fallback)
  local fields = frontmatter(text)
  local name = trim(fields.name or "")
  return {
    name = name ~= "" and name or fallback,
    description = trim(fields.description or ""),
    path = path,
  }
end

local function has_manifest(entries)
  for _, item in ipairs(entries) do
    if item.name == "SKILL.md" and not item.is_dir then
      return true
    end
  end
  return false
end

-- 目录里有 SKILL.md 就是技能，不再往下走：技能自己的 references/ 不是技能。
local function walk(dir, depth, out)
  local entries = host.fs.list(dir)
  if not entries then
    return
  end
  if has_manifest(entries) then
    local path = dir .. "/SKILL.md"
    -- 读不了的一个文件只丢这一个技能，不该丢掉整个根。
    local text = host.fs.read(path)
    if text then
      out[#out + 1] = entry(text, path, base(dir))
    end
  elseif depth > 0 then
    for _, item in ipairs(entries) do
      local hidden = item.name:match("^%.") ~= nil
      if item.is_dir and not hidden and not SKIP[item.name] then
        walk(dir .. "/" .. item.name, depth - 1, out)
      end
    end
  end
end

-- 根不存在或读不了都只是少一个根：仓库里没有 ~/.nguruvilu/skills 是常态。
local function scan_root(root, out)
  root = slash(root):gsub("/+$", "")
  if root ~= "" and host.fs.exists(root) then
    walk(root, MAX_DEPTH, out)
  end
end

--- 这一段对话看得见哪些技能目录（用户自己的 + 允许的包），按优先级排。
---
--- # 为什么不能永远返回 { home/skills, home/packs }
---
--- 提示词里的清单和 `read_skill` 都走这里。以前无条件给两个根，于是这三件事全漏了：
---   · 停用的包（全局 .ngu-disabled / 停用名单 / 本会话标记）的技能照样进提示词 ——
---     实测用户 home：22 个包目录里 14 个已停用，提示词仍列出 15 个技能（browser-use / mail / moodle / …）；
---   · 某段对话用会话层 packs = ["…"] 只允许几个包，包技能却全在；
---   · `--bare` / `--packs none` 的子代理本不该有包技能，照样看得见。
--- 分层规则和"包装载"是同一套（`pack.scope` / `pack.ledger` / `settings.session_overlay`），
--- 这里不另写一份判断，只调用它们。
---
--- opts = { session = <id>|nil, mode = "all"|"none"|<包名表>|nil, only = <包名表>|nil }
function M.roots_for(opts)
  opts = type(opts) == "table" and opts or {}
  local home = type(host.home) == "string" and slash(host.home):gsub("/+$", "") or ""
  if home == "" then
    return {}
  end
  local roots = { home .. "/skills" }

  local mode = opts.mode
  if mode == "none" then return roots end        -- --bare / --packs none：不给包技能

  local only = type(opts.only) == "table" and opts.only or (type(mode) == "table" and mode or nil)
  local session = opts.session
  local scope = package.loaded["pack.scope"]
  if session == nil and type(scope) == "table" and type(scope.session) == "function" then
    local ok, id = pcall(scope.session)
    if ok and type(id) == "string" then session = id end
  end

  -- 会话点名（sessions/<id>/settings.json 的 packs 数组）= 只有点名的包可见（和 pack.load 同一条规则）。
  if only == nil and type(session) == "string" and session ~= "" then
    local store = package.loaded["settings"]
    if type(store) == "table" and type(store.session_overlay) == "function" then
      local ok, overlay = pcall(store.session_overlay, session)
      if ok and type(overlay) == "table" and type(overlay.packs) == "table" then
        only = overlay.packs
      end
    end
  end

  local ledger = package.loaded["pack.ledger"]
  if type(ledger) ~= "table" or type(ledger.entries) ~= "function" then
    -- 账本没加载（探针 / 脚本）：退回旧行为，别把技能全变没。
    return { home .. "/skills", home .. "/packs" }
  end

  local allowed = nil
  if type(only) == "table" then
    allowed = {}
    for _, name in ipairs(only) do allowed[tostring(name)] = true end
  end
  local ok_entries, entries = pcall(ledger.entries, { session = session })
  if not ok_entries or type(entries) ~= "table" then
    return { home .. "/skills", home .. "/packs" }
  end
  local names = {}
  for name in pairs(entries) do names[#names + 1] = name end
  table.sort(names)
  for _, name in ipairs(names) do
    if allowed == nil or allowed[name] then
      local entry = entries[name]
      local dir = type(entry) == "table" and entry.dir and slash(entry.dir):gsub("/+$", "") or ""
      if dir ~= "" then
        local called, off = pcall(ledger.disabled, name, { session = session })
        if not (called and off) then
          roots[#roots + 1] = dir
        end
      end
    end
  end
  return roots
end

--- 默认根（按当前对话的全局层算）。保留旧签名：不传参数就按分层规则来。
function M.roots()
  return M.roots_for({})
end

function M.scan(roots)
  if type(roots) == "string" then
    roots = { roots }
  end
  if type(roots) ~= "table" then
    error("skills.scan: roots 必须是路径表", 2)
  end
  local all = {}
  for _, root in ipairs(roots) do
    if type(root) == "string" and root ~= "" then
      scan_root(root, all)
    end
  end
  -- 根按优先级排列，先到的同名技能赢：用户自己的不该被仓库里那份顶掉。
  local found, seen = {}, {}
  for _, skill in ipairs(all) do
    local id = skill.name:lower()
    if not seen[id] then
      seen[id] = true
      found[#found + 1] = skill
    end
  end
  table.sort(found, function(a, b)
    if a.name ~= b.name then
      return a.name < b.name
    end
    return a.path < b.path
  end)
  return found
end

return M
