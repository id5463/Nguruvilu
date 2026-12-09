-- 状态：一棵按 "a.b.c" 寻址的表，加一个不参与序列化的活对象槽。
--
-- # 为什么分成树和 publish 两处，而不是一张表
--
-- 树里的东西会被整体搬走：快照、落盘、插件用 {"op":"state","get":...} 读回去。
-- 能走这条路的只有 JSON 形状的值。publish 的东西根本不经过那些路径，所以它可以
-- 是函数、宿主句柄、带环的表，也不需要任何编码规则。
--
-- # 为什么 ToolRegistry 这类必须 publish，不能塞进树
--
-- 它装的是函数和宿主侧句柄，没有 JSON 形状。塞进树只有两个结局：编码时报错，
-- 或者更坏的——编码成 {}，读回来的人看见一张空表，据此认为一个工具都没有，
-- 然后在这个错误前提上继续跑。publish 保住的是引用本身：每次 fetch 拿到同一张
-- 表，包把注册表换掉之后，下一次 fetch 就看得见。
--
-- 反过来也一样：settings、会话摘要这类能 JSON 化的值进树，别 publish。publish
-- 出去的值没有快照，重启即消失。

local M = {}

local tree = {}
local live = {}

-- 段先试数字：数组的键是数字，而路径只有字符串。不换算的话 keys("a") 给出
-- {1, 2}，read("a.1") 却去找字符串 "1"，两边永远对不上。
local function segment_key(segment)
  local n = segment:match("^%d+$") and math.tointeger(tonumber(segment))
  return n or segment
end

local function split(path)
  if type(path) ~= "string" or path == "" then
    error(("state: 路径必须是非空字符串，收到 %s"):format(tostring(path)), 3)
  end

  local segments = {}
  -- 补一个结尾的点：gmatch 匹配不到 "a." 和 "a..b" 里的空段，会当它们不存在。
  for segment in (path .. "."):gmatch("([^.]*)%.") do
    if segment == "" then
      error(("state: 路径 %q 里有空段"):format(path), 3)
    end
    segments[#segments + 1] = segment_key(segment)
  end
  return segments
end

-- 半路撞到非表（a 是字符串时读 "a.b"）只说明这条路没有值，不是错误：read 回答
-- 的是"那里有没有东西"。
local function descend(segments)
  local node = tree
  for i = 1, #segments do
    if type(node) ~= "table" then
      return nil
    end
    node = node[segments[i]]
    if node == nil then
      return nil
    end
  end
  return node
end

-- false 是树里合法的一个值，所以 read 的"没有"只能用 nil 判断。
function M.read(path)
  return descend(split(path))
end

-- 数字键排在字符串键前面：混着比时 table.sort 会拿 1 和 "a" 相比，直接报错。
local function before(a, b)
  if type(a) ~= type(b) then
    return type(a) == "number"
  end
  return a < b
end

-- 排序是为了稳定：结果会进日志、进工具列表、进断言，pairs 的顺序每次跑都不一样。
function M.keys(path)
  local node = descend(split(path))
  if node == nil then
    return {}
  end
  if type(node) ~= "table" then
    error(("state.keys: %q 指向的值不是表"):format(path), 2)
  end

  local list = {}
  for key in pairs(node) do
    list[#list + 1] = key
  end
  table.sort(list, before)
  return list
end

-- 值不能是 nil：给表赋 nil 就是删除，而 write(p, 写错的值表达式) 悄悄删掉一个键
-- 比当场报错难查得多。
function M.write(path, value)
  if value == nil then
    error("state.write: 值不能是 nil", 2)
  end

  local segments = split(path)
  local node = tree
  for i = 1, #segments - 1 do
    local key = segments[i]
    local child = node[key]
    if child == nil then
      child = {}
      node[key] = child
    elseif type(child) ~= "table" then
      error(("state.write: %s 在 %s 处已经不是表"):format(path, tostring(key)), 2)
    end
    node = child
  end

  node[segments[#segments]] = value
  return true
end

-- 覆盖是有意的：包重载时会把新注册表再 publish 一次，要求先撤销只会多出一个接口。
function M.publish(name, obj)
  if type(name) ~= "string" or name == "" then
    error(("state.publish: 名字必须是非空字符串，收到 %s"):format(tostring(name)), 2)
  end
  if obj == nil then
    error(("state.publish: %s 的对象是 nil"):format(name), 2)
  end

  live[name] = obj
  return true
end

function M.fetch(name)
  if type(name) ~= "string" or name == "" then
    error(("state.fetch: 名字必须是非空字符串，收到 %s"):format(tostring(name)), 2)
  end
  return live[name]
end

return M
