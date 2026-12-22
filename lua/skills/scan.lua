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

-- 技能名的比较键：折叠空白 + 小写。
--
-- 名字是人写的，`Ticket-Protocol` 和 `ticket-protocol`、`a  b` 和 `a b` 在模型眼里
-- 是同一个技能（`read_skill` 也按小写匹配），而按字节比会把它们当成两个 —— 于是
-- 提示词里出现两条一样的名字，模型抄回来的那次读落到谁身上不由这里决定。
-- 提示词那一段用的是同一个键，天平的这一头在 `skills.prompt`。
local function key_of(name)
  return (tostring(name or ""):gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", "")):lower()
end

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

-- 清单文件认名字（不分大小写）：Windows 上落盘成了 `Skill.md` 的目录是真会有的，
-- 而按字节比只会得出"这个目录没有 SKILL.md"，接着往下一层走，最后这个技能凭空消失。
-- 路径用**真实的那一条**，不拼一个 `SKILL.md` 出来去读一个不存在的文件。
local function manifest_of(entries)
  for _, item in ipairs(entries) do
    if not item.is_dir and type(item.name) == "string"
      and item.name:lower() == "skill.md" then
      return item.name
    end
  end
  return nil
end

-- 名录条目自身能不能拼进路径：`host.fs.list` 只给 basename，但这条假设不该只由
-- 宿主的实现保证 —— 一个带分隔符或 `..` 的条目名能让遍历走出根去。
local function safe_child(name)
  return type(name) == "string" and name ~= "" and name ~= "." and name ~= ".."
    and not name:find("[/\\]")
end

-- 目录里有 SKILL.md 就是技能，不再往下走：技能自己的 references/ 不是技能。
local function walk(dir, depth, out)
  local listed, entries = pcall(host.fs.list, dir)
  if not listed or type(entries) ~= "table" then
    return
  end
  local manifest = manifest_of(entries)
  if manifest then
    local path = dir .. "/" .. manifest
    -- 读不了的一个文件只丢这一个技能，不该丢掉整个根。
    local ok, text = pcall(host.fs.read, path)
    if ok and type(text) == "string" then
      out[#out + 1] = entry(text, path, base(dir))
    end
  elseif depth > 0 then
    for _, item in ipairs(entries) do
      local hidden = item.name:match("^%.") ~= nil
      if item.is_dir and safe_child(item.name) and not hidden and not SKIP[item.name] then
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

  -- 账本模块不存在 = 读不了账本：和下面 `entries` 读不出来走**同一条**退化路径
  -- （只给用户自己的技能 + 报一句），不退 `home/packs`。
  --
  -- 以前这里退回 `{ home/skills, home/packs }`，理由是"探针 / 脚本环境别把技能
  -- 全变没"。但那个退路绕过的正是本函数存在的理由：`home/packs` 里是所有装过的包，
  -- 包括停用的和这段对话白名单之外的；而 `home/packs` 能不能进提示词这件事只有
  -- 账本知道（白名单、停用标记、分层都记在那里）。同一个函数里"账本读了但读不出"
  -- 时拒绝给 `home/packs`，只是因为"账本这个模块没加载"就给 —— 那是两套规则，
  -- 且破坏隔离的那一套恰好不看条件。
  --
  -- 和 `pack.load` 对齐：那里账本不可用时报告里写一条 `(账本)` 并一个包都不装，
  -- 于是工具表里没有包的工具；提示词里也就该没有包的技能，否则模型看见一份
  -- 读得到、却没有工具可用的技能清单。宁可少给（用户自己的技能照旧在），
  -- 并且这里会说出来。
  local ledger = package.loaded["pack.ledger"]
  if type(ledger) ~= "table" or type(ledger.entries) ~= "function" then
    if type(host.log) == "function" then
      host.log {
        level = "warn",
        text = "skills.scan: 没有 pack.ledger.entries，看不见哪些包允许，只给用户自己的技能",
      }
    end
    return roots
  end

  local allowed = nil
  if type(only) == "table" then
    allowed = {}
    for _, name in ipairs(only) do allowed[tostring(name)] = true end
  end
  -- pcall 收了三个值：`entries` 的失败原因在第二个返回里，只收前两个就把它丢了，
  -- 外面看到的是"账本出问题"却没有说什么问题。
  local ok_entries, entries, entries_err = pcall(ledger.entries, { session = session })
  if not ok_entries or type(entries) ~= "table" then
    -- 账本读不出来时**不**退回 `home/packs`：白名单和停用都在账本这条路上，绕过去
    -- 等于把一段对话看不见的包技能又塞回提示词（读数的人只会以为"隔离不管用"）。
    -- 少给几个包技能是保守的失败，多给是破了隔离。
    local why = tostring(ok_entries and entries_err or entries)
    if type(host.log) == "function" then
      host.log { level = "warn", text = "skills.scan: 读不了账本，这个根只给用户自己的技能：" .. why }
    end
    return { home .. "/skills" }
  end
  local names = {}
  for name in pairs(entries) do names[#names + 1] = name end
  table.sort(names)

  -- 同一个目录只给一次：账本里两个包指向同一个目录（升级残留、软链）会扫两遍，
  -- 第二遍的朗读全被同名去重丢掉，白白读一倍的磁盘。
  local seen_root = { [roots[1]] = true }
  for _, name in ipairs(names) do
    if allowed == nil or allowed[name] then
      local entry = entries[name]
      local dir = type(entry) == "table" and entry.dir and slash(entry.dir):gsub("/+$", "") or ""
      if dir ~= "" and not seen_root[dir] then
        -- `disabled` 返回 `nil, 原因`（读不了停用名单/分层）时，`pcall` 的第一个返回
        -- 是真而第二个是 nil：既不是"停用了"也不是"没停用"。以前只取第一个值，
        -- 于是判定失败静默算成"没停用"，停用标记读不到就等于全部启用。
        local called, off, off_err = pcall(ledger.disabled, name, { session = session })
        local known = called and type(off) == "boolean"
        if not known then
          -- 判不了就**当作停用**：多给技能会破隔离，少给只会少一个技能，而且这里会报。
          local why = tostring((not called) and off or off_err)
          if type(host.log) == "function" then
            host.log {
              level = "warn",
              text = ("skills.scan: %s 的停用状态判不了，按停用处理（%s）"):format(name, why),
            }
          end
        elseif not off then
          seen_root[dir] = true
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
  --
  -- 去重的键是 `key_of` 而不是逐字节的名字：`Own-Skill` 和自己的 `own-skill` 在模型
  -- 眼里是一个（`read_skill` 也按小写找），以前算两个，提示词里就并列两条。
  local found, seen = {}, {}
  for _, skill in ipairs(all) do
    local id = key_of(skill.name)
    if id ~= "" and not seen[id] then
      seen[id] = true
      found[#found + 1] = skill
    end
  end
  -- 名字（小写折叠后）相同再比路径：不做这个兜底，`Ticket` 与 `ticket` 的先后就由
  -- sort 的实现和输入顺序决定，而这份顺序会进系统提示词。
  table.sort(found, function(a, b)
    local an, bn = key_of(a.name), key_of(b.name)
    if an ~= bn then
      return an < bn
    end
    if a.name ~= b.name then
      return a.name < b.name
    end
    return a.path < b.path
  end)
  return found
end

return M
