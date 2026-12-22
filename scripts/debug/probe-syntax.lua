-- 语法检查：把内核目录下每个 .lua 都 load 一遍（只编译不执行）。
--
-- 根目录**不再写死** `I:/guruvilu-v2/lua`：换机器、或在别的目录起 exe 时它会去扫一个
-- 不存在的路径，于是 `host.fs.list` 返回 nil、循环一次都不进、最后照样打印
-- `checked 0 files, 0 bad` —— 一句"全过"把"根本没检查"也报成了绿的。
--
-- 按什么顺序找：
--   1. `NGU_LUA`：exe 自己的内核选择就是这个优先级（见 host/main.rs::kernel_dir），
--      设了它的人和运行时看的是同一份源码
--   2. `package.path` 的第一段：宿主起的 package.path 首位是**它解析出来的内核目录**
--      （`<lua_dir>/?.lua`），所以零环境变量也能跟着 exe 走
--   3. `./lua`：在仓库根目录直接跑时，相对路径最直观
-- 一个都找不到就把候选都打出来并以非 0 退出 —— 检查不到东西不该算成功。
local function trim_dir(path)
  return (path:gsub("[/\\]+$", ""))
end

local function candidate_from_package_path()
  local first = package.path and package.path:match("^([^;]+)")
  if type(first) ~= "string" then return nil end
  local dir = first:match("^(.*)[/\\]%?%.lua$")
  if type(dir) ~= "string" or dir == "" then return nil end
  return trim_dir(dir)
end

local root = nil
local tried = {}
local function try(dir, why)
  if type(dir) ~= "string" or dir == "" then return end
  dir = trim_dir(dir)
  -- 判据是 init.lua 在不在：一个空的/不存在的目录会让下面的循环安静地跑完
  -- （host.fs.list 对读不了的目录返回 nil），那种"0 files 0 bad"是假绿。
  local ok = host.fs.exists(dir .. "/init.lua")
  tried[#tried + 1] = dir .. "（" .. why .. (ok and "，有 init.lua" or "，没有 init.lua") .. "）"
  if root == nil and ok then
    root = dir
  end
end

try(type(host.env) == "function" and host.env("NGU_LUA") or nil, "NGU_LUA")
try(candidate_from_package_path(), "package.path")
try("lua", "./lua")
if root == nil and package.path then
  -- package.path 里还有后续几段（exe 旁的 .lua、cwd）：一个内核都找不到时也一并看，
  -- 至少不会漏掉"内核被内嵌展开到 home"的那种安装。
  for entry in package.path:gmatch("[^;]+") do
    local dir = entry:match("^(.*)[/\\]%?%.lua$")
    if dir and dir ~= "" then try(dir, "package.path 其余段") end
  end
end

if root == nil then
  io.stderr:write("probe-syntax: 找不到内核目录（要一个含 init.lua 的 lua/）。试过：\n")
  for _, one in ipairs(tried) do io.stderr:write("  " .. one .. "\n") end
  os.exit(1)
end

print("kernel: " .. root)
local bad, count = 0, 0
local stack = { root }
while #stack > 0 do
  local dir = table.remove(stack)
  local entries = host.fs.list(dir)
  if entries then
    for _, entry in ipairs(entries) do
      local path = dir .. "/" .. entry.name
      if entry.is_dir then
        stack[#stack + 1] = path
      elseif entry.name:match("%.lua$") then
        count = count + 1
        local text = host.fs.read(path)
        if type(text) ~= "string" then
          print("READFAIL " .. path)
          bad = bad + 1
        else
          local chunk, err = load(text, "@" .. path)
          if chunk == nil then
            print("ERROR " .. path .. ": " .. tostring(err))
            bad = bad + 1
          end
        end
      end
    end
  end
end
print(("checked %d files, %d bad"):format(count, bad))
-- 有坏文件就不是成功：退出码是"全 load 过"的另一半答案（看日志的人不该去 grep）。
if bad > 0 then os.exit(1) end
