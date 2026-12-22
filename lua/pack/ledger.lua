-- 安装账本，按作用域分层：`<home>/installed.json` 是全局层（每段对话都看得见），
-- `<home>/sessions/<id>/installed.json` 是会话层（只有那一段对话看得见）。
--
-- # 为什么是两份文件，不是一个文件里加 scope 字段
--
-- 一段对话是独立的：它装了什么、停用了什么，不该由另一个进程往同一份文件里写一个键
-- 来决定。两个会话同时跑、各写各的文件，冲突面是零；而一个文件里按 scope 分组，就得
-- 定义"两个进程同时改不同 scope"的合并规则——那是给账本加锁的另一种说法。
--
-- # 为什么留着读不懂的顶层键
--
-- 同一个 installed.json 旧版也写过（version + entries 数组）。升级内核不该顺手抹掉
-- 用户已有的记录，所以这里只动自己那一块 `packs`，其余整表编码回去，一个键不少。
--
-- # 为什么坏文件拒绝覆盖
--
-- 写盘是整表重编码。覆盖一个解析不了的文件，等于把用户还能手工救回来的字节换成
-- 一份看着正常的空账本 —— 此后校验永远说"没变过"，因为什么都没记。

local M = {}

local VERSION = 1

-- 分层规则只有 `pack.scope` 一个来源，这里再抄一遍路径拼法就是第二份真相。
--
-- 取法分两步（装配里已有就用那一份，没有才 require）：包把 `pack.scope` 换掉之后，
-- 账本读的必须是换后的那份，否则"改了分层规则却不生效"会变成一个查不到的 bug。
-- 它也只在真正要算路径时才取，于是本文件在只跑 `--script` 的环境里仍然可用。
local function scope_mod()
  local module = package.loaded["pack.scope"]
  if module ~= nil then return module end
  local ok, loaded = pcall(require, "pack.scope")
  return ok and loaded or nil
end

-- 账本里一律 `/`：Windows 两种都收，而 `/` 在日志、错误和跨平台输出里原样可读。
local function tidy(path)
  return (path:gsub("\\", "/"):gsub("/+$", ""))
end

local function trim(text) return (tostring(text):gsub("^%s+", ""):gsub("%s+$", "")) end

-- 两件不同的事分开报：宿主还没装这个函数，和装了但它处理不了这份数据。合成一句
-- "失败"的话，看见的人要么以为配置错了，要么去找不存在的坏文件。
local function host_call(fn, arg, what)
  if type(fn) ~= "function" then return nil, ("宿主还没装 %s"):format(what) end
  local ok, result, err = pcall(fn, arg)
  if not ok then return nil, ("%s 失败：%s"):format(what, tostring(result)) end
  return result, err
end

-- # 为什么在读的时候把旧账本的 entries 折成 packs
--
-- 同一个 installed.json，旧版记的是 `entries`（一次装载拆成好几条：这个 mcp、那个
-- skill），v2 记的是 `packs`（一个包一条）。只认 `packs` 就等于在升级的瞬间宣布用户
-- 什么都没装过——盘上的包目录还在，清单里却是空的。
--
-- 所以折算放在读的时候，`entries` 一个字节都不动：迁移只是内存里的一次翻译，不是一次
-- 写盘。只有本来就要写的 record 才把整表重新编码回去，那时 `packs` 已经带着折算结果、
-- `entries` 也原样还在。反过来（读一次就落盘一次）的代价，是内核只因为"看了账本一眼"
-- 就改了用户的文件，而"没装过东西"和"文件被内核顺手重写过"这两种情况此后就分不开了。
--
-- 折算出来的名字在 `packs` 里已经存在就整个不动：新格式是内核自己写的，比旧格式可信。
-- 这条规则顺带让迁移天然幂等——同一次读跑几遍都是同一个结果，`record` 写回去再读也一样。

-- 旧记录按"装载步骤"分组，没有一条直接说包装在哪。`path` / `source` 指向包目录里面，
-- 从 `packs/<id>/` 截到 `<id>` 就是安装目录；两个都截不出来（旧账本里 mcp 的 source
-- 常常是 `stdio:node bin/x.mjs` 这种相对命令行）就按 layout 的约定拼一个。
--
-- 截出来的那一段必须正好等于 `<id>`：`source` 的内容是任意的，一个包里嵌着别家包的
-- 目录时，第一个 `/packs/` 后面跟着的就未必是本包的 id。
local function cuts_at_packs(raw, id)
  if type(raw) ~= "string" then return nil end
  -- `source` 对 mcp 是 `stdio:<命令行>`、对 plugin 是 `plugin:<相对路径>`：冒号前那段
  -- 是通道名不是路径。留着它，拼出来的目录会是 `stdio:C:/...`，此后停用检查去按这个
  -- 路径找标记，永远找不到——一个"看起来有 dir 其实指不到"的记录比没有 dir 更糟。
  -- 盘符只有单个字母，靠这一点区分 `C:` 和 `stdio:`。
  local scheme = raw:match("^(%a[%w_%+%-]*):")
  if scheme ~= nil and #scheme > 1 then raw = raw:sub(#scheme + 2) end
  -- 前面补一个 `/`，`packs/<id>/...` 这种相对写法和绝对路径就走同一条分支。
  local text = "/" .. tidy(raw)
  local from = 1
  while true do
    -- `packs` 那一段不写成捕获组：find 的返回值先给 from/to，再按顺序给捕获，
    -- 多一个捕获就把 `found` 挤成字面量 "packs"。
    local start_at, stop_at, found = text:find("/packs/([^/]+)", from)
    if start_at == nil then return nil end
    -- 从匹配处往前到 `/packs/` 为止才是"截到 packs/<id>"：`stop_at` 是整条匹配的
    -- 结尾，直接 sub(2, stop_at) 会把前面不相干的那截（比如别家包的目录）一起带上。
    if found == id then return text:sub(2, start_at - 1) .. "/packs/" .. found end
    from = stop_at + 1
  end
end

-- `<名字>-<版本>` 是 install 落盘时的拼法。版本段要求三段数字，`pack-market-1.2.1`
-- 才切成 `pack-market` + `1.2.1`，而不是 `pack-market-1.2` + `1`。
local function split_pack(id)
  local name, version = id:match("^(.-)%-(%d+%.%d+%.%d+[%w%.%+%-]*)$")
  if name == nil or name == "" then return id, "" end
  return name, version
end

local function install_dir(record, id)
  -- 两个字段各试一次，不写成 `{ record.path, record.source }` 再 ipairs：旧记录里
  -- `path` 经常没有（mcp 那几条只有 `source`），表里第一格就是空洞，ipairs 会立刻
  -- 停下，`source` 就永远轮不到——两条分支只剩兜底那一条在跑。
  local dir = cuts_at_packs(record.path, id) or cuts_at_packs(record.source, id)
  if dir then return dir end
  local base = tidy(type(host.home) == "string" and host.home or "")
  -- 拼不出绝对目录就留空，让 entries() 用它自己那条兜底：一个错的路径比没有路径更糟，
  -- 停用检查会去找一个不存在的标记，然后报"没停用"。
  if base == "" then return nil end
  return base .. "/packs/" .. id
end

-- 旧文件是别人写的：`entries` 不是数组、里面混着非表、某条缺 `pack`，一律跳过而不是抛错。
-- 一条读不动不该让整个账本读不出来——这和"坏文件拒绝覆盖"是同一条理由的两面。
local function from_entries(doc)
  local list = doc.entries
  if type(list) ~= "table" then return end
  for _, record in ipairs(list) do
    local id = type(record) == "table" and record.pack or nil
    if type(id) == "string" and id:match("%S") then
      id = trim(id)
      local name, version = split_pack(id)
      if doc.packs[name] == nil then
        doc.packs[name] = {
          name = name,
          version = version,
          -- 同一个包的几条记录 scope 一样；不一样时以第一条为准，因为 `packs` 原来的
          -- 一条记录就是这么来的——先落的那条决定这个包记在哪一层。
          scope = type(record.scope) == "string" and record.scope or "global",
          dir = install_dir(record, id),
          installed_at = type(record.installed_at) == "string" and record.installed_at or "",
          -- 旧账本没记过文件哈希，清单只能空着：verify 拿到空清单就报"没变过"，
          -- 这比编一份假指纹去报"变了"要诚实。
          files = {},
        }
      end
    end
  end
end

-- 文件不存在 = 还没装过东西，不是错误；文件在却解析不了 = 错误，因为紧接着的写
-- 会把用户还能救回来的那份压平（和 settings 同一条理由）。
local function read_file(path)
  if not host.fs.exists(path) then
    return { version = VERSION, packs = {} }
  end
  local body, read_err = host.fs.read(path)
  if not body then
    return nil, ("pack.ledger: 读不了 %s：%s"):format(path, tostring(read_err))
  end
  if not body:match("%S") then
    return { version = VERSION, packs = {} }
  end

  local doc, decode_err = host_call(host.json_decode, body, "host.json_decode")
  if type(doc) ~= "table" or doc[1] ~= nil then
    return nil, ("pack.ledger: %s 不是账本（%s），文件原样没动")
      :format(path, tostring(decode_err or "顶层不是对象"))
  end
  if type(doc.packs) ~= "table" then doc.packs = {} end
  -- 只在这里挂一次：读账本的地方全都经过这个函数，迁移就不会有的路径看见了有的没看见。
  from_entries(doc)
  return doc
end

-- 读—改—写不是原子的：两个进程（或同一进程的两个协程）各读一份旧表、各写回一
-- 一份新表，后写的那份就把先写那一个包抹掉 —— 而两处调用都返回成功。
--
-- # 为什么不做锁文件
--
-- 宿主的 fs 没有独占创建（O_EXCL）也没有 rename/lockf，`host.fs.write` 是无条件
-- 覆盖。Lua 侧拿 exists→write 拼出来的"锁"在两边同一毫秒进来时两边都判"空"，
-- 那不是锁，那是一个看起来像锁的竞态 —— 写一套假的互斥比不写更坏，因为读代码
-- 的人会以为这里安全。
--
-- 真正的修法在宿主一侧：给一个 `host.fs.claim(path)`（`OpenOptions::create_new`，
-- 返回"这次是不是我拿到的"）或者 `host.fs.cas(path, 旧字节, 新字节)`（先比再换，
-- 比的是字节而不是 inode 时间）。有了任何一个，这里就是十几行：claim 拿锁 → 读 →
-- 改 → 写 → 放锁。今天没有，所以下面这套东西的定位是**窗口缩小**，不是互斥。
--
-- # 为什么是"写前重读一次 + 重试"（外加一次 stat 门槛）
--
-- 真正需要保证的只有一件事：我这份新表是基于别人最新那份算出来的。所以每轮重
-- 试都重新读原始字节、重算新表、再比一次原始字节有没有变；变了就整轮重来。单写
-- 者时它退化成一次普通写；两写者撞上时后一个重算，两个包都在。
--
-- stat 那一道是快路径上的门槛（`host.fs.list(父目录)` 那行里已经有 size 和 mtime）：
-- 账本会长到几百 KB，而绝大多数轮次里它根本没变。stat 说"没变"才走去比字节；
-- 变了或 stat 拿不到就照旧读出来比 —— 判"没变"的依据始终是字节相等，stat 只是
-- 省一次整文件读，不是第二个真相。
local MUTATE_TRIES = 8

-- 文件在不在、多大、mtime 多少。列不出父目录（权限/路径怪）就返回 nil，调用方
-- 退回"读出来比"那条路：拿不到 stat 不是失败，只是少了一道快路径。
local function stat_of(path)
  local parent, name = path:match("^(.*)/([^/]+)$")
  if not parent or not name then return nil end
  if parent == "" then parent = "/" end
  local entries = host.fs.list(parent)
  if type(entries) ~= "table" then return nil end
  for _, entry in ipairs(entries) do
    if entry.name == name then
      if entry.is_dir then return nil end
      return { size = entry.size, mtime = entry.mtime }
    end
  end
  return { absent = true }
end

local function same_stat(a, b)
  if a == nil or b == nil then return false end
  if a.absent or b.absent then return (a.absent or false) == (b.absent or false) end
  return a.size == b.size and a.mtime == b.mtime
end

-- 原子性是 host.fs.write 的责任（临时文件 + rename），这里不造第二套。目录要自己建：
-- 会话层的 `sessions/<id>/` 在第一次记账时才存在。
local function write_file(path, doc)
  local body, encode_err = host_call(host.json_encode, doc, "host.json_encode")
  if not body then
    return nil, ("pack.ledger: 编码失败（%s）"):format(tostring(encode_err))
  end
  local dir = path:match("^(.*)/[^/]+$")
  if dir then host.fs.mkdirp(dir) end
  local wrote, write_err = host.fs.write(path, body .. "\n")
  if not wrote then
    return nil, ("pack.ledger: 写不了 %s：%s"):format(path, tostring(write_err))
  end
  return true
end

--- 读—改—写：`mutate(doc)` 在拿到最新 doc 之后就地改它，返回 `doc` 或 `nil, 原因`。
--- 只在原始字节和读完时一致的情况下才落盘，否则整轮重来（见上面的理由）。
local function mutate_file(path, mutate)
  local last_why
  for _ = 1, MUTATE_TRIES do
    local before = host.fs.exists(path) and host.fs.read(path) or nil
    local before_stat = stat_of(path)
    local doc, read_err = read_file(path)
    if not doc then return nil, read_err end

    local replaced, why = mutate(doc)
    if not replaced then return nil, why end

    -- 先 stat 过一道门槛（快路径），再重新读字节比一次。
    --
    -- 两道任一不过就整轮重来：stat 说"变了"（哪怕字节没变，比如只是 mtime 被碰
    -- 了一下）宁可多读一次；stat 说"没变"而字节其实变了（同一秒里的两次写、stat
    -- 拿不到）字节比对仍然抓得住它。这两道之后到 write 之间还是有一个毫秒级的
    -- 窗口，缩不到零是因为宿主没有原子 CAS（见上面那段"真正的修法在宿主一侧"）。
    if same_stat(before_stat, stat_of(path)) then
      local now = host.fs.exists(path) and host.fs.read(path) or nil
      if now == before then
        local wrote, write_err = write_file(path, doc)
        if not wrote then return nil, write_err end
        return doc
      end
    end
    last_why = "账本在读和写之间变了"
  end
  return nil, ("pack.ledger: %s 在 %d 次重试里一直变（最后一次：%s），这次没写")
    :format(path, MUTATE_TRIES, tostring(last_why))
end

local function layers(session)
  local scope = scope_mod()
  if scope == nil then
    return nil, "pack.ledger: 没有 pack.scope，不知道账本分几层"
  end
  local list, list_err = scope.layers(session)
  if not list then
    return nil, ("pack.ledger: %s"):format(tostring(list_err))
  end
  return list
end

local function copy_of(entry)
  local out = {}
  for key, value in pairs(entry) do out[key] = value end
  return out
end

-- 契约里的 host.now 宿主还没装；没有这一行兜底，record 在宿主补齐前根本不能跑。
local function stamped()
  local ms = host.now and host.now() or os.time() * 1000
  return ("%s.%03dZ"):format(os.date("!%Y-%m-%dT%H:%M:%S", ms // 1000), ms % 1000)
end

-- `files` 收两种写法：install 扫目录得到的一列路径，和 path -> 任意值 的表（键是
-- 路径）。两种都收是因为调用方还没定，而"路径在哪"这个问题在这里只有一个答案。
local function paths(files)
  local out = {}
  for key, value in pairs(files) do
    local path = type(key) == "number" and value or key
    if type(path) ~= "string" or not path:match("%S") then
      return nil, ("pack.ledger: 文件列表里有一项不是路径（%s）"):format(tostring(path))
    end
    out[#out + 1] = tidy(path)
  end
  table.sort(out)
  return out
end

-- 相对路径按 install 的落点解析成绝对路径：账本只存绝对路径，换个工作目录再
-- verify 才不会去找一个不存在的文件。
local function resolve(path, root)
  if path:match("^/") or path:match("^%a:/") then return path end
  return root .. "/" .. path
end

local function fingerprint(list, root)
  local out = {}
  for _, path in ipairs(list) do
    local full = resolve(path, root)
    local hash, hash_err = host.fs.hash(full)
    if not hash then
      -- 算不出哈希就整条不记：记半份指纹会让 verify 报一个装的时候就不成立的"变了"。
      return nil, ("pack.ledger: 算不了 %s 的哈希：%s"):format(full, tostring(hash_err))
    end
    out[#out + 1] = { path = full, hash = hash }
  end
  return out
end

-- 装载器记的是"这几步装上了"，它不知道版本也不知道文件清单；install 记的是"这些文件
-- 落在这了"。同一个包的这两件事必须落在同一条记录上，否则一边写会把另一边抹掉。
local function steps_of(value)
  if value == nil then return nil end
  local out = {}
  for _, step in ipairs(value) do
    out[#out + 1] = {
      kind = tostring(step.kind or ""),
      id = tostring(step.id or ""),
      scope = tostring(step.scope or ""),
      stage = step.stage and tostring(step.stage) or nil,
    }
  end
  return out
end

local function layer_of(list, wanted, err_extra)
  for _, layer in ipairs(list) do
    if layer.scope == wanted then return layer end
  end
  return nil, ("pack.ledger: 要记到 %s 层%s"):format(tostring(wanted), err_extra or "")
end

--- 记一次安装 / 一次装载。`spec.scope` 说记到哪一层，不写就是全局层。
---
--- 同名包重装就是覆盖：一层里一个包只有一份记录。只给了 `files` 就保留已有的 `steps`，
--- 反之亦然——两件事都是"装了什么"，谁后写都不该把另一件抹掉。
function M.record(spec)
  if type(spec) ~= "table" then
    error("pack.ledger: record 要一张表 { name, version, files, scope }", 2)
  end
  local name = type(spec.name) == "string" and trim(spec.name) or ""
  if name == "" then
    error("pack.ledger: record 缺 name", 2)
  end
  if spec.files ~= nil and type(spec.files) ~= "table" then
    error("pack.ledger: record 的 files 必须是表", 2)
  end
  local scope = scope_mod()
  if scope == nil then
    return nil, "pack.ledger: 没有 pack.scope，不知道账本分几层"
  end
  local version = type(spec.version) == "string" and spec.version or ""
  local wanted = spec.scope or scope.GLOBAL

  local list, list_err = layers(spec.session)
  if not list then return nil, list_err end
  local layer, layer_err = layer_of(list, wanted, "，而当前没有会话（给 session 或 NGU_SESSION）")
  if not layer then return nil, layer_err end

  -- 只有调用方**确实知道**目录时才写它。
  --
  -- 两个调用方的知识不一样：`pack.install` 知道自己把它放在哪（`spec.dir`），
  -- 而 `loader.apply` 记账只记"哪几步装上了"，它压根不知道目录 —— 传进来是空的。
  -- 以前这里把"空"当成"按约定重算"，于是装载一轮就把 install 写好的目录覆盖成
  -- `<home>/packs/<名字>-<版本>`，而它手里没有版本 → `<名字>-`。磁盘上明明好着，
  -- 下一次装载却报"目录不存在 …/packs/fake-plugin-"，看起来像包坏了。
  local known = type(spec.dir) == "string" and tidy(spec.dir) ~= "" and tidy(spec.dir) or nil

  -- 算好的那一条，交给下面按层过滤的扫描自己用（`pack.list` 要 scope 和 disabled）。
  -- 放在外面是为了让 `mutate_file` 多轮重试时每次都用同一份输入算出新表，而返回值
  -- 仍然是最终落盘的那一条。
  local chosen
  local doc, mutate_err = mutate_file(layer.ledger, function(current)
    local existing = current.packs[name]
    local entry = type(existing) == "table" and copy_of(existing) or {}
    local existing_version = type(existing) == "table" and type(existing.version) == "string"
      and existing.version or ""
    local fallback_version = version ~= "" and version or existing_version
    local root = known
      or (tidy(host.home or "") .. ("/packs/%s-%s"):format(name, fallback_version))

    entry.name = name
    if version ~= "" or entry.version == nil then entry.version = version end
    entry.scope = layer.scope
    entry.dir = known or entry.dir or root
    entry.installed_at = entry.installed_at or stamped()

    if spec.files ~= nil then
      local names, paths_err = paths(spec.files)
      if not names then return nil, paths_err end
      local files, hash_err = fingerprint(names, root)
      if not files then return nil, hash_err end
      entry.files = files
    elseif entry.files == nil then
      entry.files = {}
    end

    if spec.steps ~= nil then
      entry.steps = steps_of(spec.steps)
    end

    current.version = VERSION
    current.packs[name] = entry
    chosen = entry
    return current
  end)
  if not doc then return nil, mutate_err end
  return chosen
end

--- 一段对话看得见的全部包，`name -> entry`。会话层同名覆盖全局层。
---
--- `opts.scope` 给了就只读那一层——卸载要知道某条记录到底记在哪一层，合并后的结果
--- 答不了这个问题。`opts.session = false` 表示"只算全局"。
function M.entries(opts)
  opts = type(opts) == "table" and opts or {}
  local scope = scope_mod()
  if scope == nil then
    return nil, "pack.ledger: 没有 pack.scope，不知道账本分几层"
  end
  local list, list_err = layers(opts.session)
  if not list then return nil, list_err end

  local only = opts.scope
  if only ~= nil and only ~= scope.GLOBAL and only ~= scope.SESSION then
    return nil, ("pack.ledger: 认不出 scope %q，只有 global / session"):format(tostring(only))
  end

  local out = {}
  for _, layer in ipairs(list) do
    if only == nil or layer.scope == only then
      local doc, read_err = read_file(layer.ledger)
      if not doc then return nil, read_err end
      for name, entry in pairs(doc.packs) do
        if type(entry) == "table" then
          local copy = copy_of(entry)
          copy.scope = layer.scope
          copy.dir = copy.dir or (tidy(host.home or "") .. ("/packs/%s-%s")
            :format(name, copy.version or ""))
          -- 全局先、会话后，所以这个循环的顺序就是优先级：后读到的覆盖先读到的。
          out[name] = copy
        end
      end
    end
  end
  return out
end

--- 一个包在这一段对话里算不算停用：全局标记或会话标记，任一存在就是停用。
function M.disabled(name, opts)
  opts = type(opts) == "table" and opts or {}
  local packs, packs_err = M.entries { session = opts.session }
  if not packs then return nil, packs_err end
  local entry = packs[name]
  local dir = type(entry) == "table" and entry.dir or nil
  local scope = scope_mod()
  if scope == nil then return nil, "pack.ledger: 没有 pack.scope" end
  return scope.disabled(name, dir, opts.session)
end

--- 重算一个包的每个文件，跟装的时候比。`{ok, changed = {path...}}`。
function M.verify(name, opts)
  local packs, packs_err = M.entries(opts)
  if not packs then return nil, packs_err end

  local entry = packs[name]
  if type(entry) ~= "table" then
    return nil, ("pack.ledger: %s 不在账本里"):format(tostring(name))
  end

  local changed = {}
  for _, file in ipairs(entry.files or {}) do
    -- 文件没了时 hash 返回 nil，本来就记不出相等 —— 删掉和改过都是"变了"，校验要
    -- 的就是这个，不必先 exists 再 hash（那是多一个窗口，不是多一道保险）。
    local hash = host.fs.hash(file.path)
    if hash ~= file.hash then
      changed[#changed + 1] = file.path
    end
  end
  return { ok = #changed == 0, changed = changed }
end

--- 账本里所有包，按名字排序（pairs 的顺序每次跑都不一样，而这份结果会进日志）。
---
--- 每一行都带 `scope` 和 `disabled`：合并之后"这个包是这段对话自己的、还是全局的、
--- 有没有被停用"必须还能看出来，否则卸载时无从选择该动哪一层。
function M.list(opts)
  local packs, packs_err = M.entries(opts)
  if not packs then return nil, packs_err end

  local scope = scope_mod()
  local out = {}
  for name, entry in pairs(packs) do
    out[#out + 1] = {
      name = name,
      version = entry.version or "",
      scope = entry.scope or (scope and scope.GLOBAL or "global"),
      dir = entry.dir,
      steps = type(entry.steps) == "table" and #entry.steps or 0,
      -- 停用是"用户不要它了"，和"装没装"是两件事：清单里不带这个标记，调用方就只能
      -- 自己去读三个文件才敢决定要不要装载。
      disabled = scope ~= nil
        and scope.disabled(name, entry.dir, opts and opts.session) == true or false,
      installed_at = entry.installed_at or "",
      files = type(entry.files) == "table" and #entry.files or 0,
    }
  end
  table.sort(out, function(a, b) return a.name < b.name end)
  return out
end

--- 两条路径（全局/会话），给调用方打印用。
function M.layers(session) return layers(session) end

return M
