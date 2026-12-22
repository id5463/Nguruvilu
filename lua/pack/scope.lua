-- 包的作用域：一层是全局（所有对话共用），一层是会话（只有这一段对话看见）。
--
-- # 为什么这件事单独一个文件回答
--
-- 装、卸、账本、装载器、skills 扫描五处都要回答同一个问题——"这个包在这一段对话里
-- 算不算装上了、算不算可用"。各写一遍的话，迟早出现"卸载只写了会话层、装载器只看
-- 全局层"这种每处单看都对、合起来就是错的局面。分层规则只在这里。
--
-- # 为什么全局层就是 home 本身，不另开子目录
--
-- `$NGU_HOME/installed.json` 是老版本的账本，机器上已经有它。全局层原地不动，会话层
-- 才是新目录，升级不会让已有的包在升级瞬间全部"没装过"。
--
-- # 为什么当前会话 id 从 state 取，而不是给宿主加 host.session_id
--
-- 会话 id 是 Lua 生成的（`session.new`），宿主从头到尾不知道有这么个东西。给它一个
-- `host.session_id` 只会变成一个"等 Lua 先告诉它"的转发函数，那条路还得再定义一次
-- 谁在什么时候告诉它。而契约 §5.2 的 `state` 正是跨模块传值的口子：不需要 require
-- 兄弟模块，不落盘（会话 id 是这一次对话的事实，重启即失效，正该是这个生命周期）。
-- `NGU_SESSION` 环境变量是第二条路：子进程拿得到，而 state 传不过进程边界。
--
-- # 为什么停用标记分成两处存
--
-- 全局标记仍然放在包目录里（`.ngu-disabled`）：那是老版本的位置，机器上已有的标记
-- 必须继续生效，而且"这个包在磁盘上就是停用的"这件事与当前有没有会话无关。
-- 会话标记放在 `sessions/<id>/disabled/<包名>`：一个标记文件一个包，删掉会话目录就
-- 把这个对话的决定一起带走。判断"停没停用"于是只有一条规则：两个位置里任一存在。

local M = {}

local GLOBAL, SESSION = "global", "session"

M.GLOBAL, M.SESSION = GLOBAL, SESSION

-- 包目录里的标记文件名。和 `pack.uninstall` 是同一个东西，写在两处就成了两个名字。
M.MARKER = ".ngu-disabled"

local function slash(path) return (path:gsub("\\", "/"):gsub("/+$", "")) end

-- home 是所有层拼出来的根。没有它就没有任何一层，所以这里是唯一一次报错的地方。
local function home()
  local dir = host.home
  if type(dir) ~= "string" or dir == "" then
    return nil, "pack.scope: 宿主没给 host.home，不知道包和账本在哪"
  end
  return slash(dir)
end

-- 会话 id 要拼进路径：不拦分隔符和 `..`，一次 `pack uninstall --scope session`
-- 就能把标记写到 home 外面去。
local function check(id)
  if type(id) ~= "string" or id == "" then
    return nil, "pack.scope: 会话 id 必须是非空字符串"
  end
  if id:find("[/\\]") or id:find("%.%.") then
    return nil, ("pack.scope: 会话 id 里有路径成分：%q"):format(id)
  end
  return id
end

--- 当前是哪一段对话。没有正在跑的会话时给 nil，不报错。
---
--- 先看 state 再看环境：同一进程里 state 是准确的、当场写进去的那一份；环境变量只在
--- 自己是子进程时才有意义，而子进程的 state 还没人写过。
function M.session()
  local state = package.loaded["state"]
  if type(state) == "table" and type(state.read) == "function" then
    local ok, id = pcall(state.read, "session.current")
    if ok and type(id) == "string" and id ~= "" then
      return (check(id))
    end
  end
  local raw = type(host.env) == "function" and host.env("NGU_SESSION") or os.getenv("NGU_SESSION")
  return (check(raw))
end

--- 一层的全部路径。顺序就是合并顺序：全局先，会话后（会话覆盖全局）。
---
--- `session` 显式给了就只列它；没给就按"当前会话"算，而当前没有会话时只列全局层——
--- 一段没开始的对话不该让每个读账本的地方先报一次错。
function M.layers(session)
  local base, base_err = home()
  if not base then return nil, base_err end

  local out = {
    {
      scope = GLOBAL,
      dir = base,
      ledger = base .. "/installed.json",
      disabled = base .. "/disabled",
    },
  }

  local id = session
  if id == nil then
    id = M.session()
  elseif id ~= false then
    local fine, id_err = check(id)
    if not fine then return nil, id_err end
    id = fine
  end
  if id and id ~= false then
    out[#out + 1] = {
      scope = SESSION,
      session = id,
      -- 会话目录与 `sessions/<id>.jsonl` 同名同层：一段对话的所有派生状态都在一处，
      -- 删会话时不用去别的地方找它留下的标记。
      dir = base .. "/sessions/" .. id,
      ledger = base .. "/sessions/" .. id .. "/installed.json",
      disabled = base .. "/sessions/" .. id .. "/disabled",
    }
  end
  return out
end

--- 某一层放"包名标记文件"的目录。
---
--- 全局层的标记是包目录里的 `.ngu-disabled`，不是这里；全局层问这里只可能是在找
--- `<home>/disabled/`，那是个不存在的约定，所以直接拒绝，免得调用方以为它成立了。
function M.disabled_dir(scope, session)
  if scope == GLOBAL then
    return nil, "pack.scope: 全局停用标记在包目录里的 .ngu-disabled，不在这里"
  end
  local list, list_err = M.layers(session)
  if not list then return nil, list_err end
  for _, layer in ipairs(list) do
    if layer.scope == SESSION then return layer.disabled end
  end
  return nil, "pack.scope: 要在会话层操作，而当前没有会话"
end

--- 停用名单（home 下的 packs-disabled.json）。
---
--- 为什么要一份总名单：停用标记原本写在包目录里的 .ngu-disabled，但服务器上的账本
--- 常常和磁盘对不上（账本写 browser-use-1.1.0，磁盘是 1.0.0）—— 于是"写标记"写进
--- 一个不存在的路径，失败且没人看得见。UI 上就表现成"包停不掉"。
--- 名单按**包名**记，与目录无关。
local DISABLED_FILE = "packs-disabled.json"

local function disabled_path()
  return (host.home or ".") .. "/" .. DISABLED_FILE
end

--- 名单里的包名集合。
---
--- # 为什么读的时候容忍坏文件、写的时候不容忍
---
--- 读：这份文件是"用户决定不要哪些包"的记录，不是"装了什么"的真相。它坏掉（半截
--- 写、手改错）时把整台机器上所有包都当成停用，比"少停几个"更糟——用户会看到自己
--- 的包突然全没了。所以读的时候坏文件当空表，但**要说一句**：以前它静默当空表，
--- 于是"停用名单坏了"的表现是"停过的包自己回来了"，没有任何线索。
---
--- 写：`disable` / `enable` 都是读一份过来改一个名字再整表写回。坏文件在那一读里
--- 已经变成空表了 —— 写回去就把用户原来那份（也许还能手工救的）名单**整份换成**
--- 只有这一个名字的新名单，此前所有停用决定全部消失。所以写之前用严格读法再读
--- 一次，读不懂就拒绝写，和 `pack.ledger` 的"坏文件拒绝覆盖"是同一条理由。
function M.disabled_list()
  local out = {}
  local text = host.fs.read(disabled_path())
  if type(text) ~= "string" then return out end
  local ok, decoded = pcall(host.json_decode, text:gsub("^\239\187\191", ""))
  if not ok or type(decoded) ~= "table" or decoded[1] == nil and next(decoded) ~= nil then
    if type(host.log) == "function" then
      host.log { level = "warn", text = ("停用名单 %s 读不懂，这次当成空的（文件没动）")
        :format(disabled_path()) }
    end
    return out
  end
  for _, entry in ipairs(decoded) do
    if type(entry) == "string" then out[entry] = true end
  end
  return out
end

-- 写路径用的严格读法：`nil, 原因` 表示"文件在但读不懂，别覆盖它"。
local function read_list_strict()
  local path = disabled_path()
  if not host.fs.exists(path) then return {} end
  local text = host.fs.read(path)
  if type(text) ~= "string" then return nil, ("读不了 %s"):format(path) end
  if not text:match("%S") then return {} end
  local ok, decoded = pcall(host.json_decode, text:gsub("^\239\187\191", ""))
  -- 合法形态只有数组（元素是包名）。一个对象或标量说明这不是我们写的那份东西。
  if not ok or type(decoded) ~= "table" then
    return nil, ("%s 不是合法 JSON，拒绝覆盖"):format(path)
  end
  if decoded[1] == nil and next(decoded) ~= nil then
    return nil, ("%s 不是包名数组，拒绝覆盖"):format(path)
  end
  local out = {}
  for _, entry in ipairs(decoded) do
    if type(entry) == "string" then out[entry] = true end
  end
  return out
end

local function write_list(set)
  local names = {}
  for name in pairs(set) do names[#names + 1] = name end
  table.sort(names)
  local ok, err = host.fs.write(disabled_path(), host.json_encode(names))
  if not ok then return nil, err end
  return true
end

--- 把一个包记进停用名单。返回是否成功、失败原因。
function M.disable(name)
  if type(name) ~= "string" or name == "" then return nil, "包名不对" end
  local set, list_err = read_list_strict()
  if not set then return nil, ("写不了停用名单：%s"):format(tostring(list_err)) end
  set[name] = true
  local ok, err = write_list(set)
  if not ok then return nil, ("写不了停用名单：%s"):format(tostring(err)) end
  return true
end

--- 从停用名单里去掉一个包。
function M.enable(name)
  if type(name) ~= "string" or name == "" then return nil, "包名不对" end
  local set, list_err = read_list_strict()
  if not set then return nil, ("写不了停用名单：%s"):format(tostring(list_err)) end
  set[name] = nil
  local ok, err = write_list(set)
  if not ok then return nil, ("写不了停用名单：%s"):format(tostring(err)) end
  return true
end

--- 一个包在某一段对话里算不算停用。`dir` 是这个包的安装目录，nil 表示不知道。
---
--- 只读三个文件，不解码任何东西：停用是"用户决定不要它了"，而这个决定已经落在文件
--- 存在与否上，不该再有一个字段来重复它。
function M.disabled(name, dir, session)
  if type(name) ~= "string" or not name:match("%S") then
    return nil, ("pack.scope: 包名不对（%s）"):format(tostring(name))
  end

  -- 总名单优先：它和包目录在不在无关，是"用户说了不要它"的直接记录。
  local listed = M.disabled_list()
  if listed[name] then return true end

  if type(dir) == "string" and dir ~= "" and host.fs.exists(slash(dir) .. "/" .. M.MARKER) then
    return true
  end

  local list, list_err = M.layers(session)
  if not list then return nil, list_err end
  for _, layer in ipairs(list) do
    if layer.scope == SESSION and host.fs.exists(layer.disabled .. "/" .. name) then
      return true
    end
  end
  return false
end

--- 往某个位置写一个包名标记文件（会话层停用的实现）。已经在就是幂等成功。
function M.mark(dir, name)
  if type(dir) ~= "string" or dir == "" then
    return nil, "pack.scope: 没有目录可写标记"
  end
  local path = slash(dir) .. "/" .. name
  if host.fs.exists(path) then return true end
  local made, mkdir_err = host.fs.mkdirp(slash(dir))
  if not made then
    return nil, ("pack.scope: 建不了 %s：%s"):format(dir, tostring(mkdir_err))
  end
  local wrote, write_err = host.fs.write(path,
    ("disabled for this session only; the pack itself is untouched.\n"))
  if not wrote then
    return nil, ("pack.scope: 写不了 %s：%s"):format(path, tostring(write_err))
  end
  return true
end

--- 撤掉一个包名标记文件。不存在也算成功：重复启用是幂等的。
function M.unmark(dir, name)
  if type(dir) ~= "string" or dir == "" then return true end
  local path = slash(dir) .. "/" .. name
  if not host.fs.exists(path) then return true end
  local removed, remove_err = host.fs.remove(path)
  if not removed then
    return nil, ("pack.scope: 删不了 %s：%s"):format(path, tostring(remove_err))
  end
  return true
end

--- 一段对话里所有"只在这段对话停用"的包名。装载器按它过滤，`pack list` 按它报。
function M.disabled_names(session)
  local list, list_err = M.layers(session)
  if not list then return nil, list_err end
  local out = {}
  for _, layer in ipairs(list) do
    if layer.scope == SESSION and host.fs.exists(layer.disabled) then
      local entries = host.fs.list(layer.disabled)
      for _, entry in ipairs(entries or {}) do
        if not entry.is_dir then out[#out + 1] = entry.name end
      end
    end
  end
  table.sort(out)
  return out
end

return M
