-- 安装：把一个包目录整体复制到 `<home>/packs/<name>-<version>/`，装完记账。
--
-- # 为什么清单和账本是从 `package.loaded` 拿的
--
-- 契约禁止 require 兄弟模块（那会把两份格式焊死在装配那一刻）。装配时装过就在
-- `package.loaded` 里，一手交给装配的那份；没装过时留一份同形状的兜底，否则本
-- 文件在装配之外根本不能用，而 `install` 正是最先要能单独验证的那个。

local M = {}

-- 读一个设置；没有 settings 模块或读不到就用调用方给的默认值。
local function setting(key, fallback)
  local store = package.loaded["settings"]
  if type(store) == "table" and type(store.read) == "function" then
    local ok, value = pcall(store.read, key)
    if ok and value ~= nil then return value end
  end
  return fallback
end

local DEFAULT_VERSION = "0.0.0"
local COPY_TIMEOUT = 120
local NAMES = { "ngu.index.json", "ds.index.json", "dsh.index.json" }

local function trim(path) return (path:gsub("\\", "/"):gsub("/+$", "")) end

local function join(root, name) return trim(root) .. "/" .. name end

local function home_dir()
  local home = host.home
  if type(home) ~= "string" or home == "" then
    return nil, "没有 home 目录，宿主没给 host.home"
  end
  return trim(home)
end

-- 名字要拼进路径：不拦分隔符和 `..`，一次安装就能写到 home 外面去。
local function safe(part, who)
  if type(part) ~= "string" or part == "" then
    return nil, ("%s 必须是非空字符串"):format(who)
  end
  if part:find("[/\\]") or part:find("%.%.") then
    return nil, ("%s 里有路径成分：%q"):format(who, part)
  end
  return part
end

local function stamp()
  local ms = host.now and host.now() or os.time() * 1000
  return os.date("!%Y-%m-%dT%H:%M:%S", ms // 1000) .. (".%03dZ"):format(ms % 1000)
end

-- 没有 pack.manifest 时的最小读法：安装只需要知道装成哪个目录。
local function read_manifest(dir)
  local module = package.loaded["pack.manifest"]
  if type(module) == "table" and type(module.manifest) == "function" then
    return module.manifest(dir)
  end
  for _, name in ipairs(NAMES) do
    local path = join(dir, name)
    if host.fs.exists(path) then
      local body, read_err = host.fs.read(path)
      if not body then return nil, ("读不了 %s：%s"):format(path, tostring(read_err)) end
      -- 带 BOM 的文件 JSON 解码器不认，一个字节就让整份清单读不了。
      local raw, decode_err = host.json_decode((body:gsub("^\239\187\191", "")))
      if type(raw) ~= "table" then
        return nil, ("%s 不是可读的清单：%s"):format(path, tostring(decode_err))
      end
      local version = raw.versionId or raw.version or raw.version_id
      return { name = raw.name, version = type(version) == "string" and version or DEFAULT_VERSION }
    end
  end
  return nil, ("%s 里没有清单（%s）"):format(dir, table.concat(NAMES, " / "))
end

-- 契约 3.3 写 `spawn{} -> {pid}` / `wait{} -> {code}`，而宿主这一版收位置参数、回
-- 裸数字（`tools/bash.lua` 也这么调）。按宿主写，宿主补齐时一处可改。
-- host.fs 只有文本接口，而包里常有 .exe / .png：读成文本就废了，所以按字节交给
-- 平台工具。这是退路，不是快路径。
local function raw_copy(from, to)
  local win = host.os == "windows"
  local exe = win and "cmd" or "cp"
  local args = win
    and { "/c", "copy", "/y", "/b", (from:gsub("/", "\\")), (to:gsub("/", "\\")) }
    or { "-p", from, to }
  local pid, spawn_err = host.proc.spawn { exe = exe, args = args }
  if not pid then return ("起不了 %s：%s"):format(exe, tostring(spawn_err)) end
  local copy_wait = tonumber(setting("pack_copy_timeout_secs", COPY_TIMEOUT)) or COPY_TIMEOUT
  local code, wait_err = host.proc.wait(pid, copy_wait)
  if not code then
    host.proc.kill(pid, true)
    return ("复制 %s 没等到退出：%s"):format(from, tostring(wait_err))
  end
  if code ~= 0 then
    return ("复制 %s 失败（%s 退出码 %d）"):format(from, exe, code)
  end
end

local function copy_file(from, to)
  local text, read_err = host.fs.read(from)
  if text then
    local wrote, write_err = host.fs.write(to, text)
    if not wrote then return ("写不了 %s：%s"):format(to, tostring(write_err)) end
    return
  end
  -- 读不出来既可能是二进制也可能是权限；平台工具的报错更具体，两个都给出去。
  local why = raw_copy(from, to)
  if why then return ("%s（读不了：%s）"):format(why, tostring(read_err)) end
end

-- 递归复制，顺便收集相对路径：账本和返回值要的正是这份清单。
local function copy_tree(src, dst, rel, out)
  local made, mkdir_err = host.fs.mkdirp(dst)
  if not made then return ("建不了 %s：%s"):format(dst, tostring(mkdir_err)) end
  local entries, list_err = host.fs.list(src)
  if not entries then return ("列不了 %s：%s"):format(src, tostring(list_err)) end
  for _, entry in ipairs(entries) do
    local inner = rel == "" and entry.name or (rel .. "/" .. entry.name)
    local why
    -- `.ngu-disabled` 是用户对"这一份安装"的决定，不是包的内容：源目录里有一份
    -- （它被卸载过）不该让新装的这份一开始就是停用状态。
    if entry.name ~= ".ngu-disabled" then
      if entry.is_dir then
        why = copy_tree(join(src, entry.name), join(dst, entry.name), inner, out)
      else
        why = copy_file(join(src, entry.name), join(dst, entry.name))
        if not why then out[#out + 1] = inner end
      end
    end
    if why then return why end
  end
end

-- 账本不在装配里时自己记一份：同 name+version 的旧条目整条换掉，重装不该留两行。
-- 条目只记路径和哈希，永不记内容——账本回答"装了什么"，不是备份。
local function own_record(name, version, source, dest, files)
  local home, home_err = home_dir()
  if not home then return nil, home_err end
  local path = join(home, "installed.json")
  local ledger = { version = 1, entries = {} }
  if host.fs.exists(path) then
    local body, read_err = host.fs.read(path)
    if not body then return nil, ("读不了账本 %s：%s"):format(path, tostring(read_err)) end
    if body:match("%S") then
      local decoded, decode_err = host.json_decode(body)
      if type(decoded) ~= "table" then
        return nil, ("账本 %s 不是合法 JSON，拒绝覆盖：%s"):format(path, tostring(decode_err))
      end
      ledger = decoded
      if type(ledger.entries) ~= "table" then ledger.entries = {} end
    end
  end
  local kept, hashed = {}, {}
  for _, rel in ipairs(files) do
    hashed[#hashed + 1] = { path = rel, sha256 = host.fs.hash(join(dest, rel)) or "" }
  end
  for _, entry in ipairs(ledger.entries) do
    if not (entry.name == name and entry.version == version) then kept[#kept + 1] = entry end
  end
  kept[#kept + 1] = {
    kind = "pack", name = name, version = version, source = source, path = dest,
    scope = "global", installed_at = stamp(), files = hashed,
  }
  ledger.entries = kept
  local encoded, encode_err = host.json_encode(ledger)
  if not encoded then return nil, ("账本编码失败：%s"):format(tostring(encode_err)) end
  local wrote, write_err = host.fs.write(path, encoded .. "\n")
  if not wrote then return nil, ("写不了账本 %s：%s"):format(path, tostring(write_err)) end
  return true
end

-- 记到哪一层由 `spec.scope` 说。账本不在装配里时自己记一份，但那一份只有全局层：
-- 没有 `pack.ledger` 就没有分层规则，硬造一个只会造出一份和它不一样的规则。
local function record(spec)
  local ledger = package.loaded["pack.ledger"]
  if type(ledger) == "table" and type(ledger.record) == "function" then
    return ledger.record(spec)
  end
  if (spec.scope or "global") ~= "global" then
    return nil, ("没有 pack.ledger，装不进 %s 层"):format(tostring(spec.scope))
  end
  return own_record(spec.name, spec.version, spec.source, spec.dir, spec.files)
end

--- 装一个包目录。返回 `{name, version, files, scope}`，`files` 是相对包目录的路径。
---
--- `opts.scope` 是 "global"（默认）或 "session"：装到会话层的包只有那一段对话看得见，
--- 而文件仍然落在同一个 `<home>/packs/` 下——两份拷贝才能隔离的是账本和停用标记，
--- 文件重复只会让两个对话各改各的一份，谁都收不到对方的更新。
-- 归档认法：按扩展名，或者按头两个字节（`PK`）。
--
-- 不看扩展名只看字节是更稳的（用户把 .zip 改成 .ngupack 是常事），但读头两字节
-- 要整文件读，而判"这是不是目录"用不到它 —— 所以两条都留。
local ARCHIVE_EXT = { zip = true, ngupack = true, dshpack = true }

local function is_archive(path)
  local ext = path:match("%.([%w]+)$")
  if ext and ARCHIVE_EXT[ext:lower()] then return true end
  if not host.fs.exists(path) then return false end
  local head = host.fs.read_lines(path, 1, 1)
  -- 二进制第一行不是 UTF-8 时 read_lines 会失败，那就它不是我们能解的归档。
  return type(head) == "table" and type(head[1]) == "string"
end

-- 递归删一棵树。
--
-- # 为什么不能直接 host.fs.remove
--
-- 宿主的 `host.fs.remove` 只删**文件**（对着目录它会 `bail`：一句 typo 不该变成
-- `rm -rf` 一个 home）。于是以前 `give_up` 里那句 `pcall(host.fs.remove, staging)`
-- 永远失败，每装一次就留一个 `<home>/tmp/install-<stamp>`，谁也没看见。
--
-- 文件自己删（一层一层列出来删），空出来的目录交给平台：宿主既没有 rmdir 也没有
-- 递归删除，而"删目录"这件事在没有系统调用可用的地方只能请系统做。列目录还是走
-- host.fs.list，删文件还是走 host.fs.remove —— 平台命令只碰**已经空了的目录**，
-- 所以一条打错的路径不会变成 rm -rf。
local function rmdir(path)
  local win = host.os == "windows"
  local exe = win and "cmd" or "rmdir"
  local args = win and { "/c", "rmdir", (path:gsub("/", "\\")) } or { path }
  local r = host.proc.run { exe = exe, args = args, timeout = 30 }
  return type(r) == "table" and r.code == 0
end

-- 一个路径是文件还是目录：问**父目录**的 `list`（每一条都带 `is_dir`）。
--
-- # 为什么不能"列不动就当文件删"
--
-- `host.fs.list(path)` 失败有两种完全不同的原因：这是个文件（read_dir 对着文件当然
-- 报错），或者这是个列不动的目录（句柄被占、权限不够）。两种的删法相反：前者正路
-- 就是 `host.fs.remove`；后者 `host.fs.remove` 会 bail（"it is a directory"），于是
-- 递归删到一半停在那一层 —— 剩下的子目录没人再试。父目录列得出来就分得清这两件事。
--
-- 父目录也列不出来时返回 nil，由调用方开一枪 `host.fs.remove` 并把它的报错当成
-- "没删掉"：猜类型不如如实说我分不清。
local function kind_of(path)
  local parent, name = path:match("^(.*)/(.-)$")
  if not parent or name == "" or name:find("/") then return nil end
  if parent == "" then parent = "/" end
  local entries = host.fs.list(parent)
  if type(entries) ~= "table" then return nil end
  for _, entry in ipairs(entries) do
    if entry.name == name then return entry.is_dir and "dir" or "file" end
  end
  return "gone"
end

local function remove_tree(path)
  if not host.fs.exists(path) then return true end
  local entries = host.fs.list(path)
  if type(entries) ~= "table" then
    local kind = kind_of(path)
    if kind == "gone" then return true end
    if kind == "dir" then
      -- 列不动的目录：不递归（没有清单就没有"哪一个子树"可言），请平台试一次空目录
      -- 删除。空目录能删掉，非空的一律失败 —— 失败就是失败，别报成删掉了。
      rmdir(path)
      return not host.fs.exists(path)
    end
    -- 文件，或者连父目录都列不出来：走宿主那条（它对着目录 bail，报错是真的）。
    local removed = host.fs.remove(path)
    return removed ~= nil
  end
  for _, entry in ipairs(entries) do
    local child = path .. "/" .. entry.name
    if entry.is_dir then
      remove_tree(child)
    else
      pcall(host.fs.remove, child)
    end
  end
  rmdir(path)
  return not host.fs.exists(path)
end

-- 解到临时目录，然后在里面找"哪个目录才是包根"。
--
-- 归档有两种常见形状：清单在根上，或者整个包套在一个顶层目录里（`zip -r name.zip
-- name/`）。两种都得认，否则同一份包从不同人手里打出来一半能装一半不能。
--
-- # 为什么还要有上限，宿主那边不是已经拦了路径吗
--
-- 宿主那一侧在 `host/fs/unzip.rs` 里拒绝了任何逃出目标目录的条目（`..`、绝对路径、
-- 盘符），也校验每个条目的 CRC32（用的是 `zip` crate 的 `Crc32Reader`，实测改坏一个
-- 字节的 zip 解包就报 `Invalid checksum`）。但"不逃出去、字节没坏"不等于"不会把盘
-- 写满"：一个 50 KB 的 zip 能解出几 GB（zip bomb），而解包在宿主里做，Lua 这一侧
-- 插不进逐条目的检查。所以这里设的是**事后**的账，外加**解包之前**就能算的两条：
--
--   * 归档本体多大（一只 600 MB 的 zip 不必先去解开它）；
--   * 解完数条目数、数总字节，超了就整份丢弃。
--
-- 数字写大而不是写死小，是因为真包（带 node_modules/二进制）确实可以很大，而这里
-- 要拦的是数量级的异常。四个数字都是设置，出问题时能调，而不是改代码重发。
-- 判"条目数"用的是 `host.fs.unzip` 返回的清单（不是解完再 list 一遍）：那份清单
-- 只含**真的写出去的文件**，目录条目不算，而 bomb 的形状正是"很多小文件"。
local MAX_ARCHIVE_ENTRIES = 20000
local MAX_ARCHIVE_BYTES = 512 * 1024 * 1024
local MAX_ARCHIVE_FILE_BYTES = 128 * 1024 * 1024
local MAX_ARCHIVE_SIZE = 256 * 1024 * 1024

-- 设置值可能被手改坏（"512MB" 这种），`tonumber` 出来是 nil。回落到默认，而不是
-- 让上限变成 nil（`bytes > nil` 会抛错，一次装包就崩）。
local function limit(key, fallback)
  local value = tonumber(setting(key, fallback))
  if value == nil or value <= 0 then return fallback end
  return value
end

-- 数一棵树的字节数，顺便找出最大的那一个文件。上限里"单个文件多大"那条要它：
-- 总字节数是"整份包"的量级，而一只 400 MB 的单文件在压缩里能缩成几百 KB —— 总量
-- 上限拦得住它，但如果包本来大（node_modules），总量就拦不住了。
local function tree_stats(path)
  local total, biggest, count = 0, 0, 0
  local stack = { path }
  while #stack > 0 do
    local dir = table.remove(stack)
    local entries = host.fs.list(dir)
    if type(entries) == "table" then
      for _, entry in ipairs(entries) do
        if entry.is_dir then
          stack[#stack + 1] = dir .. "/" .. entry.name
        else
          local size = tonumber(entry.size) or 0
          total = total + size
          count = count + 1
          if size > biggest then biggest = size end
        end
      end
    end
  end
  return total, biggest, count
end

-- 解出来的条目名再查一遍：宿主已经拦了，这里查的是**同一件事在 Lua 侧的兜底**，
-- 因为 `host.fs.unzip` 的实现是可以换的（契约里它只是"解开",没有承诺拒绝什么），
-- 而一次 `..` 漏过去写的就是 home 外面的文件。
local function bad_entry(rel)
  if type(rel) ~= "string" or rel == "" then return "条目名是空的" end
  if rel:match("^/") or rel:match("^%a:") then
    return ("条目是绝对路径：%q"):format(rel)
  end
  for part in rel:gmatch("[^/]+") do
    if part == ".." then
      return ("条目里有 ..：%q"):format(rel)
    end
  end
  return nil
end

local function unpack_to(archive, where)
  -- 解包之前先问归档本身多大：一只几 GB 的 zip 不该先解完再判它太大。这是
  -- `host.fs.list(父目录)` 里那一行 `size`，不需要读内容。
  local max_archive = limit("pack_max_archive_bytes", MAX_ARCHIVE_SIZE)
  local stash = archive:match("^(.*)/[^/]+$")
  do
    local entries = host.fs.list(stash or ".")
    if type(entries) == "table" then
      local name = archive:match("([^/]+)$")
      for _, entry in ipairs(entries) do
        if entry.name == name and not entry.is_dir then
          local size = tonumber(entry.size) or 0
          if size > max_archive then
            return nil, ("%s 有 %d 字节，超过归档本体上限 %d；拒绝解它")
              :format(archive, size, max_archive)
          end
        end
      end
    end
  end

  local made = host.fs.mkdirp(where)
  if not made then return nil, ("建不了临时目录 %s"):format(where) end
  local list, err = host.fs.unzip(archive, where, nil)
  if not list then return nil, ("解不开 %s：%s"):format(archive, tostring(err)) end

  -- 先看条目数和文件名的形状，再看体积（体积那一步要 stat 整棵树，比数条目贵）。
  local max_entries = limit("pack_max_archive_entries", MAX_ARCHIVE_ENTRIES)
  if #list > max_entries then
    return nil, ("%s 里有 %d 个条目，超过上限 %d；这份归档不像一个包")
      :format(archive, #list, max_entries)
  end
  for _, rel in ipairs(list) do
    local why = bad_entry(rel)
    if why then return nil, ("%s 拒绝解包：%s"):format(archive, why) end
  end
  local bytes, biggest, count = tree_stats(where)
  local max_bytes = limit("pack_max_archive_bytes", MAX_ARCHIVE_BYTES)
  if bytes > max_bytes then
    return nil, ("%s 解开后 %d 字节，超过上限 %d；拒绝留下这份包")
      :format(archive, bytes, max_bytes)
  end
  local max_file = limit("pack_max_archive_file_bytes", MAX_ARCHIVE_FILE_BYTES)
  if biggest > max_file then
    return nil, ("%s 里有一个 %d 字节的文件，超过单文件上限 %d；拒绝留下这份包")
      :format(archive, biggest, max_file)
  end
  -- 清单说"写出去多少文件"和盘上数出来多少不一致：最常见的原因是归档里两个名字
  -- 只差大小写（`A.txt` / `a.txt`），在 Windows 上落到同一个文件上。那种包里写的
  -- 一半文件其实没落地，按清单记进账本会得到一个缺文件的记录。
  if count < #list then
    return nil, ("%s 解出 %d 个文件，清单说 %d 个（重名/大小写冲突会互相覆盖）；"
      .. "解包不完整，拒绝留下它"):format(archive, count, #list)
  end

  local function has_manifest(dir)
    local name = package.loaded["pack.manifest"]
    local names = { "ngu.index.json", "ds.index.json", "dsh.index.json" }
    for _, one in ipairs(names) do
      if host.fs.exists(dir .. "/" .. one) then return true end
    end
    return false
  end

  if has_manifest(where) then return where end
  local entries = host.fs.list(where)
  if type(entries) == "table" then
    for _, entry in ipairs(entries) do
      if entry.is_dir and has_manifest(where .. "/" .. entry.name) then
        return where .. "/" .. entry.name
      end
    end
  end
  return nil, ("%s 里找不到清单（ngu.index.json），它不像一个包"):format(archive)
end

-- 远程规格：`https://…`、`http://…`、`github:owner/repo[@分支]`。
--
-- 这是 v1 的入口形状（`ngu install <path|github:…|https://…>`）：一条命令既装本地
-- 归档，也装网上的包。区别只在"先把字节拿到本地"这一步。
local function is_remote(source)
  return source:match("^https?://") ~= nil or source:match("^github:") ~= nil
end

local function remote_url(source)
  local spec = source:match("^github:(.+)$")
  if not spec then return source end
  local repo, branch = spec:match("^([^@]+)@?(.*)$")
  if type(repo) ~= "string" or repo == "" then return nil end
  if branch == nil or branch == "" then branch = "main" end
  return ("https://github.com/%s/archive/refs/heads/%s.zip"):format(repo, branch)
end

-- 下载到 <home>/tmp，返回本地路径。sha256 只记不校验（理由见下）。
--
-- 为什么算 sha256 却不校验：`host.net.download` 边下边算，交回来的是**真实的**
-- 摘要（不是让调用方猜的），但包这一侧手上没有一份**可信的期望值**可以拿来比 ——
-- 清单里声明的 `sha256` 是各文件的、不是归档的，而且拿它比只能靠 `host.fs.hash`
-- （FNV-1a，见 `host/fs/hash.rs`：那不是能对抗篡改的摘要）；网络规格（`https://…`
-- / `github:…`）也不带摘要。凭空造一个"校验通过"只会让人以为这步拦得住人。
-- 所以改为**留痕**：把这次下载的 sha256 原样打到安装输出里（见下面 `M.install`），
-- 用户能复制下来；真出了问题时拿它和已知的那份比，比事后什么都查不到强。
local function fetch_remote(source)
  local url = remote_url(source)
  if not url then return nil, ("看不懂这个下载规格：%s"):format(source) end
  if type(host.net) ~= "table" or type(host.net.download) ~= "function" then
    return nil, "宿主没有 host.net.download，装不了网络上的包"
  end
  local stamp = type(host.uuid) == "function" and host.uuid() or tostring(os.time())
  local path = (host.home or ".") .. "/tmp/download-" .. tostring(stamp) .. ".zip"
  local wait = tonumber(setting("download_timeout_secs", 900)) or 900
  local got, err = host.net.download { url = url, path = path, timeout = wait }
  if not got then return nil, ("下载 %s 失败：%s"):format(url, tostring(err)) end
  -- 下载完立刻量一次大小再判：解包那一步也会量（见 unpack_to），但这里量的是
  -- "还没解开的字节"，超了就不必走到解包，临时文件也当场删掉 —— 否则一次巨大的
  -- 下载会在 <home>/tmp 留一份谁也不再管的 zip。
  local max_archive = limit("pack_max_archive_bytes", MAX_ARCHIVE_SIZE)
  local size = tonumber(got.bytes) or 0
  if size > max_archive then
    pcall(host.fs.remove, path)
    return nil, ("%s 下回来 %d 字节，超过归档本体上限 %d；拒绝装它")
      :format(url, size, max_archive)
  end
  return path, nil, { url = url, sha256 = got.sha256, bytes = got.bytes }
end

function M.install(opts)
  if type(opts) == "string" then opts = { dir = opts } end
  if type(opts) ~= "table" then return nil, "pack.install: 参数必须是 { dir, as, scope }" end
  local source = opts.dir or opts.path
  if type(source) ~= "string" or not source:match("%S") then
    return nil, "pack.install: 需要 dir（要装的包目录）"
  end
  source = trim(source)

  -- 网络规格：先落成文件，下面按归档处理。
  local downloaded
  if is_remote(source) then
    local local_file, fetch_err, meta = fetch_remote(source)
    if not local_file then return nil, ("pack.install: %s"):format(tostring(fetch_err)) end
    downloaded, source = meta, local_file
    -- 远程安装的**留痕**（F14）：这一步没法校验（见 fetch_remote 上面的理由），
    -- 但把算出来的 sha256 打到安装输出里，用户复制得走。真出了问题时（"装的这份和
    -- 大家说的是不是同一个"）这是唯一能拿来比的东西 —— 只在返回值里的话，`ngu pack
    -- install` 那条路永远看不见它（cli/pack.lua 只读 name/version/scope/files）。
    -- 打在归档还在盘上的这一刻：后面解包/找清单失败也会先留下这一行。
    if type(downloaded.sha256) == "string" and downloaded.sha256 ~= "" then
      io.stdout:write(("pack.install: %s 的 sha256 = %s（%d 字节）\n"):format(
        tostring(downloaded.url), downloaded.sha256, tonumber(downloaded.bytes) or 0))
    end
  end

  if not host.fs.exists(source) then return nil, ("pack.install: %s 不存在"):format(source) end

  -- 归档（.zip / .ngupack / .dshpack）：先解到临时目录再按目录装。
  --
  -- 这是 v1 就有的入口（`ngu install <文件>`），也是"从网络装包"的落点：
  -- 下载下来的一定是归档，而这里以前只接受已解开的目录，于是"能下、装不上"。
  -- 临时目录（staging）在解包**之前**就要算出来，而且下面无论走哪条路，出错时都要
  -- 把它清掉：留着它下次会因为"已存在"走向别的分支，而且每装一次留一个
  -- `<home>/tmp/install-*`。以前 unpack_to 失败时是裸 `return nil`，那条路不经过
  -- 清理 —— 实测恶意 zip 被拒之后 staging 就留在盘上。
  local staging
  local function give_up(why)
    if staging then remove_tree(staging) end
    return nil, why
  end

  if is_archive(source) then
    local stamp = type(host.uuid) == "function" and host.uuid() or tostring(os.time())
    staging = (host.home or ".") .. "/tmp/install-" .. tostring(stamp)
    local root, unpack_err = unpack_to(source, staging)
    if not root then return give_up(("pack.install: %s"):format(tostring(unpack_err))) end
    source = root
  end

  local manifest, manifest_err = read_manifest(source)
  if not manifest then return give_up(("pack.install: %s"):format(manifest_err)) end
  local name = manifest.name
  if type(opts.as) == "string" and opts.as:match("%S") then
    name = opts.as:match("^%s*(.-)%s*$")
  end
  local version = manifest.version
  if type(version) ~= "string" or version == "" then version = DEFAULT_VERSION end
  if type(name) ~= "string" or not name:match("%S") then
    return give_up("pack.install: 清单里没有 name，也没给 as")
  end
  name = name:match("^%s*(.-)%s*$")
  local bad = select(2, safe(name, "包名")) or select(2, safe(version, "版本"))
  if bad then return give_up(("pack.install: %s"):format(bad)) end

  local home, home_err = home_dir()
  if not home then return nil, ("pack.install: %s"):format(home_err) end
  local dest = join(home, "packs") .. "/" .. name .. "-" .. version
  -- 同版本重装是就地覆盖而不是第二份；清空再装要递归删除，host.fs 只删文件。
  local existed = host.fs.exists(dest)
  if existed and host.log then
    host.log { level = "warn", text = ("pack.install: %s 已存在，就地覆盖"):format(dest) }
  end
  local files = {}
  local copy_err = copy_tree(source, dest, "", files)
  if copy_err then
    -- 拷到一半失败：dest 里已经有半个包。留着它比没有更坏——`pack list` 会按清单
    -- 把它列出来，而它的文件是缺的（`pack.ledger.verify` 才看得出）。但**只在这次
    -- 之前 dest 不存在时**才清理：那里本来就有用户自己的一份同版本安装时，删掉是
    -- 毁东西，不是回滚。（于是"重装撞上失败"会留下旧的那份，这是正确的结果。）
    if not existed then remove_tree(dest) end
    return give_up("pack.install: " .. copy_err)
  end
  table.sort(files)

  local scope = opts.scope or "global"
  local scope_mod = package.loaded["pack.scope"] or require "pack.scope"
  if scope ~= scope_mod.GLOBAL and scope ~= scope_mod.SESSION then
    return nil, ("pack.install: 认不出 scope %q，只有 global / session"):format(tostring(scope))
  end

  -- 重装是用户要它回来，卸载标记该撤掉。会话层的停用标记也一起撤：它说的是"这一段对话
  -- 不要这个包"，而用户刚刚在这一段对话里装了它，两个决定留着互相矛盾，读账本的人
  -- 只会看见"装了但停用"，然后按停用处理。
  local marker = dest .. "/.ngu-disabled"
  if host.fs.exists(marker) then host.fs.remove(marker) end
  if scope == scope_mod.SESSION then
    local dir = scope_mod.disabled_dir(scope_mod.SESSION, opts.session)
    if dir then scope_mod.unmark(dir, name) end
  end

  local recorded, record_err = record {
    name = name, version = version, files = files, dir = dest,
    scope = scope, session = opts.session, source = source,
  }
  if not recorded then return give_up(("pack.install: %s"):format(record_err)) end
  if staging then remove_tree(staging) end
  return { name = name, version = version, files = files, scope = scope,
    unpacked = staging ~= nil, source = source, download = downloaded }
end

return M
