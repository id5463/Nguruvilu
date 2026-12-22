-- `read_skill`：按名字取回一份 SKILL.md 的正文。
--
-- # 为什么要有这个工具
--
-- 提示词里只有 name + description（渐进披露第一级），正文留在磁盘上。模型看完清单
-- 决定"这个技能有用"之后得有个动作把它读进来 —— 没有这个工具，第二级就只能靠模型
-- 自己拿路径去 `read`，而那要求它相信清单里的路径、并且猜得出 frontmatter 该跳过。
--
-- 返回里带上技能目录：第三级是模型自己去翻 `references/` `scripts/`，路径不给它，
-- 它就得再猜一次。

local M = {}

local function trim(text) return (text:gsub("^%s+", ""):gsub("%s+$", "")) end

-- 兄弟模块从 package.loaded / state 取而不是 require：契约 §2。两处都取不到就报出来，
-- 不自己再扫一遍目录 —— 那份遍历写第二遍，清单里列的名字和这里能读的名字迟早分岔。
--
-- 但只查 package.loaded 是不成立的：`--script` / 探针 / `--bare` 这类按需装载的入口
-- 还没把 `skills.scan` 装进 package.loaded，于是 `read_skill` 在那种场合**必然**报
-- "内核里没有 skills.scan" —— 一句谎话（模块就在磁盘上），而且它把一次探针假失败
-- 伪装成内核缺件。`read.lua` 的 `tools.image`、`pack.lua` 的 `pack.load` 早就都是
-- "先 loaded，再 pcall(require)"；这里跟同一条路：require 只在 loaded 取不到时才走，
-- 所以正常回合里装配好的那一份仍然是同一个对象（不会装出两个扫描器）。
local function scanner()
  local module = package.loaded["skills.scan"]
  if type(module) == "table" and type(module.scan) == "function" then return module end
  local state = package.loaded["state"]
  if type(state) == "table" and type(state.fetch) == "function" then
    local ok, live = pcall(state.fetch, "skills.scan")
    if ok and type(live) == "table" and type(live.scan) == "function" then return live end
  end
  local ok, loaded = pcall(require, "skills.scan")
  if ok and type(loaded) == "table" and type(loaded.scan) == "function" then return loaded end
end

-- frontmatter 不返回：name 和 description 已经在提示词的清单里，再给一遍只是让
-- 正文的第一段看起来像重复。留着 `---` 边界反而让人以为文件内容到那里为止。
local function body_of(text)
  local clean = text:gsub("^\239\187\191", ""):gsub("\r\n", "\n")
  if not clean:match("^%-%-%-%s*\n") then return clean end
  local at = clean:find("\n%-%-%-%s*\n", 4)
  if not at then return clean end
  return (clean:sub(at + 4):gsub("^%s*\n", ""))
end

local function fail(message)
  return { text = message, ok = false }
end

local function find(name)
  local module = scanner()
  if not module then
    return nil, "read_skill: 内核里没有 skills.scan，读不到技能目录"
  end
  -- 和提示词里的清单同一批根：按这段对话的包分层算（roots_for），不是全局扫 home/packs。
  -- `--bare` / `--packs none` 的 mode 由 cli.main 的 tools_for 写进 state（工具拿不到 flags）。
  local roots = nil
  if type(module.roots_for) == "function" then
    local state = package.loaded["state"]
    local mode = nil
    if type(state) == "table" and type(state.read) == "function" then
      local okm, got = pcall(state.read, "packs.mode")
      if okm then mode = got end
    end
    local okr, list = pcall(module.roots_for, { mode = mode })
    if okr and type(list) == "table" then roots = list end
  end
  if roots == nil then
    roots = type(module.roots) == "function" and module.roots() or {}
  end
  local found, err = module.scan(roots)
  if type(found) ~= "table" then
    return nil, ("read_skill: 扫描失败：%s"):format(tostring(err))
  end
  -- 大小写不敏感：技能名是人写的，模型复述时大小写常常不对，而这不该是一次失败。
  local wanted = trim(name):lower()
  local names = {}
  for _, skill in ipairs(found) do
    if trim(skill.name):lower() == wanted then return skill end
    names[#names + 1] = skill.name
  end
  if #names == 0 then
    return nil, "read_skill: 一个技能也没扫到（技能目录是空的）"
  end
  table.sort(names)
  return nil, ("read_skill: 没有名为 %q 的技能。可用：%s")
    :format(name, table.concat(names, ", "))
end

--- 读一个技能的正文。`args.name` 是提示词清单里那个反引号里的名字。
function M.read(args)
  if type(args) ~= "table" then
    return fail("read_skill: 参数必须是表 { name }")
  end
  local name = args.name
  if type(name) ~= "string" or trim(name) == "" then
    return fail("read_skill: name 必须是非空字符串")
  end

  local skill, err = find(name)
  if not skill then
    return fail(err)
  end

  local text, read_err = host.fs.read(skill.path)
  if not text then
    return fail(("read_skill: 读不了 %s：%s"):format(skill.path, tostring(read_err)))
  end

  local dir = skill.path:gsub("/+[^/]*$", "")
  local header = ("%s（%s）\n\n"):format(skill.name, dir)
  return {
    text = header .. body_of(text)
      .. ("\n\n…技能目录：%s（references/ scripts/ assets/ 需要时自己读）"):format(dir),
    ok = true,
  }
end

-- 注册表按工具名找 handler（`module["read_skill"]`），文件名和函数名分岔过一次，
-- 表现是"工具静默不出现" —— 别名在这里补上，两种入口都是同一个函数。
M.read_skill = M.read
M.run = M.read

M.def = {
  name = "read_skill",
  description = "读一个技能的正文（SKILL.md）。name 用技能清单里反引号中的名字。",
  schema = {
    type = "object",
    properties = {
      name = { type = "string", description = "技能名，如 ticket-protocol" },
    },
    required = { "name" },
  },
  handler = M.read,
}

return M
