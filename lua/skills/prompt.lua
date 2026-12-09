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
local function flat(text)
  return (tostring(text or ""):gsub("%s+", " "):match("^%s*(.-)%s*$"))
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
  table.sort(ordered, function(a, b) return a.name < b.name end)

  local lines = { "## 技能", "技能是一份写在 SKILL.md 里的指令，按需读取。", "" }
  for _, skill in ipairs(ordered) do
    local line = ("- `%s`"):format(flat(skill.name))
    local description = flat(skill.description)
    if description ~= "" then
      line = line .. "：" .. description
    end
    local path = flat(skill.path)
    if path ~= "" then
      line = line .. ("（路径：%s）"):format(path)
    end
    lines[#lines + 1] = line
  end
  return table.concat(lines, "\n")
end

return M
