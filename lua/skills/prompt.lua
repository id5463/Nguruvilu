-- 把技能清单渲染成系统提示词里的一栏。
--
-- # 为什么只渲染 name + description + 路径
--
-- 这是渐进披露的第一级：这一栏永远在上下文里，所以每多一个字都是每个回合的成本，
-- 而正文（第二级）只有在模型决定用它时才读。一个技能压到一行，几十个技能也只是一个
-- 小段；把正文塞进来就会在模型还没决定要不要用之前先把窗口吃掉一半。

local M = {}

-- 描述不截断。它常以 "Use when …" 结尾，那半句正是模型判断用不用的依据；截到几百字
-- 恰好把依据切掉，留下一段读起来像简介的东西。真正该省的是正文（第二级），不是这里。
--
-- 但"不截断"不能是"没有上限"：SKILL.md 是别人写的文件，一份把整篇文档粘进
-- description 的技能会让这一栏在每个回合都吃掉窗口。所以这里给的长度上限只防
-- 病态文件（实测本机 15 个技能最长的一份 831 字，上限之内，谁都不动）；真超了
-- 也不是从尾巴一刀切——保留开头（这是什么）和结尾（通常是"什么时候用"）。
local NAME_MAX = 100
local DESC_MAX = 1000
-- 路径留尾：前几段是 home 前缀，真正有用的是结尾的 `<技能目录>/SKILL.md`。
local PATH_MAX = 260

local function flat(text)
  return (tostring(text or ""):gsub("%s+", " "):match("^%s*(.-)%s*$"))
end

-- 按字节切会把一个多字节字符切成半个，那半个字符进请求体就是非法 UTF-8（JSON 编码
-- 会把它变成替换符，日志里也认不出来）。把首尾那半个剪掉。
local function utf8_trim(text)
  local size = #text
  local at = size
  while at > 0 and text:byte(at) >= 0x80 and text:byte(at) < 0xC0 do at = at - 1 end
  if at > 0 then
    local lead = text:byte(at)
    local need = (lead >= 0xF0 and 4) or (lead >= 0xE0 and 3) or (lead >= 0xC0 and 2) or 1
    if size - at + 1 < need then text = text:sub(1, at - 1) end
  end
  while #text > 0 and text:byte(1) >= 0x80 and text:byte(1) < 0xC0 do
    text = text:sub(2)
  end
  return text
end

-- 超长时保留首尾、省略中间。切点尽量落在空白上，别把一个词切一半。
--
-- `limit` 是这一段的**总**预算，省略号算在里面：以前是"取 limit 字节，再拼上
-- ` … `"，于是真正的上限是 limit + 5（实测 DESC_MAX=1000 渲染出 1004 字节）。
-- 一个叫"上限"的常量得是上限，否则读代码的人只能靠渲染一遍来确认它到底管多长。
local MARK = " … "
local function clip(text, limit)
  if #text <= limit then return text end
  local room = limit - #MARK
  if room < 2 then return utf8_trim(text:sub(1, limit)) end
  local head = math.floor(room * 0.55)
  local tail = room - head
  local left = utf8_trim(text:sub(1, head))
  local space = left:match("^.*()%s")
  if space and space > head // 2 then left = left:sub(1, space - 1) end
  local right = utf8_trim(text:sub(-tail))
  local after = right:find("%s")
  if after and after < tail // 2 then right = right:sub(after + 1) end
  return left .. MARK .. right
end

-- 路径留尾、名字留头。同样把省略号算进预算里。
local function clip_tail(text, limit)
  if #text <= limit then return text end
  local room = limit - 3
  if room < 1 then return "…" end
  local right = utf8_trim(text:sub(-room))
  local after = right:find("[/\\]")
  if after and after < room // 2 then right = right:sub(after + 1) end
  return "…" .. right
end

--- 渲染成一段 markdown。没有技能时返回 nil：空标题比没有标题更让人以为坏了。
function M.render(skills)
  local ordered = {}
  for _, skill in ipairs(type(skills) == "table" and skills or {}) do
    if type(skill) == "table" and type(skill.name) == "string" and flat(skill.name) ~= "" then
      ordered[#ordered + 1] = skill
    end
  end
  if #ordered == 0 then
    return nil
  end
  -- 扫描结果已经排过序，这里再排一次：清单的顺序会进请求体，同样的输入必须产生
  -- 逐字节相同的提示词，否则缓存和 diff 都没法用。
  --
  -- 排序键必须构成**全序**：只比 name 的话，两个名字只差大小写（或只差空白折叠
  -- 结果相同）的条目就落在同一个键上，它们的先后由 sort 的实现细节、甚至输入的
  -- 顺序决定 —— 那就是"同样的技能集合、两次不同的提示词"。所以先比折叠小写后的
  -- 名字（和 `skills.scan` 同一把尺子，两处的顺序才对得上），再比原名、路径、
  -- 描述，兜底到描述之后不再有并列。
  local function key(skill) return flat(skill.name):lower() end
  table.sort(ordered, function(a, b)
    local ak, bk = key(a), key(b)
    if ak ~= bk then return ak < bk end
    local an, bn = flat(a.name), flat(b.name)
    if an ~= bn then return an < bn end
    local ap, bp = flat(a.path), flat(b.path)
    if ap ~= bp then return ap < bp end
    return flat(a.description) < flat(b.description)
  end)

  -- 名字（不分大小写）相同的只留第一条：提示词里出现两个一模一样的反引号名字时，
  -- 模型抄回来的那次 `read_skill` 会落到哪一条不由这里决定。
  local unique, seen = {}, {}
  for _, skill in ipairs(ordered) do
    local key = flat(skill.name):lower()
    if not seen[key] then
      seen[key] = true
      unique[#unique + 1] = skill
    end
  end

  local lines = { "## 技能", "技能是一份写在 SKILL.md 里的指令，按需读取。", "" }
  for _, skill in ipairs(unique) do
    local line = ("- `%s`"):format(clip(flat(skill.name), NAME_MAX))
    local description = clip(flat(skill.description), DESC_MAX)
    if description ~= "" then
      line = line .. "：" .. description
    end
    local path = flat(skill.path)
    if path ~= "" then
      line = line .. ("（路径：%s）"):format(clip_tail(path, PATH_MAX))
    end
    lines[#lines + 1] = line
  end
  return table.concat(lines, "\n")
end

return M
