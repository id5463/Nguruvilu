-- 整合包：一份清单声明"这套东西要哪些包"，一条命令全装。
--
-- # 为什么要有这一层
--
-- 装一个包是 `pack.install <一个来源>`。但"我这套东西"从来不是一个包：它是一组
-- 包 + 几个系统软件（比如导出 PDF 要 TeX Live）。一个个手敲既记不住也复现不了，
-- 而"别人拿到这份清单能装出一样的东西"正是整合包存在的理由。
--
-- # 清单长什么样
--
-- ```json
-- {
--   "name": "starter",
--   "version": "1.0.0",
--   "catalogue": "https://…/index.json",
--   "requires": [
--     { "name": "texlive", "check": "pdflatex --version",
--       "install": "winget install -e --id …", "why": "导出 PDF 要用" }
--   ],
--   "packs": [
--     { "name": "judge", "version": "1.0.0", "url": "https://…" },
--     "documents"
--   ]
-- }
-- ```
--
-- `packs` 里可以只写名字，这时去 `catalogue` 里查（格式和包商城的 index.json 一样：
-- `packs: [{name, version, url, …}]`）。`requires` 是系统层面依赖，和包不是一回事。
--
-- # 三条行为约定
--
-- 1. **幂等**：账本里已有同名同版本的包就跳过。重复跑一份整合包不该重装任何东西。
-- 2. **每条都有结局**：装上了 / 跳过了 / 失败了+原因，逐条报出来。整份清单里有一条
--    失败不中止其余的 —— 装一半的整合包比没装更难查，但"因为第三条失败所以第四条
--    也没试"会让人以为第四条本身有问题。
-- 3. **记账**：装完把"这份清单 → 这批包"写进 `<home>/bundles.json`。这是"我这一套
--    是怎么来的"的唯一答案，卸载和复现都要它。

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

local function trim(text) return (tostring(text or ""):gsub("^%s+", ""):gsub("%s+$", "")) end

local function need(name)
  local module = package.loaded[name]
  if type(module) ~= "table" then return nil end
  return module
end

local function stamp()
  local ms = host.now and host.now() or os.time() * 1000
  return ("%s.%03dZ"):format(os.date("!%Y-%m-%dT%H:%M:%S", ms // 1000), ms % 1000)
end

--- 一份清单的路径。整合包不按名字分目录：它们是"一次安装的记录"，不是可装载的包。
local function ledger_path()
  return (host.home or ".") .. "/bundles.json"
end

local function read_doc()
  local path = ledger_path()
  if not host.fs.exists(path) then return { version = 1, bundles = {} } end
  local body = host.fs.read(path)
  if type(body) ~= "string" or not body:match("%S") then return { version = 1, bundles = {} } end
  local ok, doc = pcall(host.json_decode, body)
  if not ok or type(doc) ~= "table" then
    -- 文件在但读不懂。**绝不**在这里返回一张空表让 `append_doc` 整表写回：那等于
    -- 把用户还能手工救回来的字节换成一份看着正常的空记录，此后谁也看不出曾经装过
    -- 哪些整合包。和 `pack.ledger` 的"坏文件拒绝覆盖"同一条理由。
    return nil, ("整合包账本 %s 不是合法 JSON：%s"):format(path, tostring(doc))
  end
  if type(doc.bundles) ~= "table" then doc.bundles = {} end
  return doc
end

local function write_doc(doc)
  local body, err = host.json_encode(doc)
  if not body then return nil, ("整合包账本编码失败：%s"):format(tostring(err)) end
  local dir = ledger_path():match("^(.*)/[^/]+$")
  if dir then host.fs.mkdirp(dir) end
  local wrote, why = host.fs.write(ledger_path(), body .. "\n")
  if not wrote then return nil, ("整合包账本写不进去：%s"):format(tostring(why)) end
  return true
end

-- 一条记录追加进 bundles.json。和 `pack.ledger` 的 mutate_file 同一条道理，也同一
-- 种做法：读→改→写期间别人可能也写了这份文件，所以每轮重读原始字节、重算新表、
-- 落盘前再比一次；变了就整轮重来。（宿主没有原子 CAS，所以窗口缩到最小而不是零；
-- 这里不写"锁文件"——没有 O_EXCL 的锁在并发下是假的，比不做更坏，见 pack/ledger。）
local APPEND_TRIES = 8

local function append_doc(record)
  local path = ledger_path()
  local last_why
  for _ = 1, APPEND_TRIES do
    local before = host.fs.exists(path) and host.fs.read(path) or nil
    local doc, read_err = read_doc()
    if not doc then return nil, read_err end
    doc.bundles[#doc.bundles + 1] = record
    local now = host.fs.exists(path) and host.fs.read(path) or nil
    if now == before then
      local wrote, why = write_doc(doc)
      if not wrote then return nil, why end
      return true
    end
    last_why = "bundles.json 在读和写之间变了"
  end
  return nil, ("整合包账本在 %d 次重试里一直变（%s），这条记录没写"):format(
    APPEND_TRIES, tostring(last_why))
end

-- 远程还是本地：和 `pack.install` 用同一套判据。
local function is_remote(source)
  return source:match("^https?://") ~= nil or source:match("^github:") ~= nil
end

local function fetch_text(url)
  if type(host.net) ~= "table" or type(host.net.download) ~= "function" then
    return nil, "宿主没有 host.net.download"
  end
  local stamp_id = type(host.uuid) == "function" and host.uuid() or tostring(os.time())
  local path = (host.home or ".") .. "/tmp/fetch-" .. tostring(stamp_id) .. ".json"
  local wait = tonumber(setting("download_timeout_secs", 300)) or 300
  local got, err = host.net.download { url = url, path = path, timeout = wait }
  if not got then return nil, tostring(err) end
  local body = host.fs.read(path)
  pcall(host.fs.remove, path)
  if type(body) ~= "string" then return nil, ("读不了下载下来的 %s"):format(url) end
  return body
end

--- 读一份清单。`source` 可以是本地路径、URL，或者已经解好的表。
function M.read(source)
  if type(source) == "table" then return source end
  if type(source) ~= "string" or not source:match("%S") then
    return nil, "整合包清单要么是路径，要么是 URL"
  end
  local body
  if is_remote(source) then
    local err
    body, err = fetch_text(source)
    if not body then return nil, ("下载清单 %s 失败：%s"):format(source, tostring(err)) end
  else
    body = host.fs.read(source)
    if type(body) ~= "string" then return nil, ("读不了 %s"):format(source) end
  end
  local ok, doc = pcall(host.json_decode, body)
  if not ok or type(doc) ~= "table" then
    return nil, ("%s 不是一份整合包清单（JSON 解不开）"):format(source)
  end
  return doc
end

-- 目录（catalogue）：包名 → {version, url}。和包商城的 index.json 同一个形状。
local function catalogue_of(bundle)
  local doc = bundle.catalogue
  if doc == nil then return nil end
  if type(doc) == "table" then return doc end
  local body, err = fetch_text(doc)
  if not body then return nil, ("目录 %s 取不到：%s"):format(tostring(doc), tostring(err)) end
  local ok, parsed = pcall(host.json_decode, body)
  if not ok or type(parsed) ~= "table" then return nil, ("目录 %s 不是 JSON"):format(tostring(doc)) end
  return parsed
end

local function lookup(catalogue, name)
  for _, entry in ipairs(type(catalogue) == "table" and catalogue.packs or {}) do
    if type(entry) == "table" and (entry.name == name) then return entry end
  end
  return nil
end

-- 一条 `packs` 条目 → {name, version, url}。字符串就是"只给了名字"。
local function entry_of(raw)
  if type(raw) == "string" then return { name = trim(raw) } end
  if type(raw) ~= "table" then return nil end
  return {
    name = trim(raw.name),
    version = raw.version and trim(raw.version) or nil,
    url = raw.url and trim(raw.url) or nil,
  }
end

-- 跑一条 shell 命令。返回 ok、退出码、输出（合并后的文本）。
local function shell(command, timeout)
  if type(command) ~= "string" or not command:match("%S") then return false, nil, "空命令" end
  local exe, args
  if host.os == "windows" then
    exe, args = "cmd", { "/c", command }
  else
    exe, args = "sh", { "-c", command }
  end
  local out, err = host.proc.run { exe = exe, args = args, timeout = timeout or 120 }
  if not out then return false, nil, tostring(err) end
  local function join(list)
    local parts = {}
    for _, line in ipairs(type(list) == "table" and list or {}) do parts[#parts + 1] = line end
    return table.concat(parts, "\n")
  end
  return out.code == 0, out.code, (join(out.stdout) .. join(out.stderr))
end

-- 系统依赖：先 check，通了就跳过；不通就把命令**打出来**再执行，装完再 check 一次。
--
-- 打印不是闸门：装什么必须看得见（TeX Live 是几个 GB、几十分钟）。但也不拦 ——
-- 这份清单是用户自己拿来的，里面的 install 就是他想要的那条命令。
local function provide(one, report)
  local name = trim(one.name) ~= "" and trim(one.name) or "(未命名依赖)"
  local check, install = one.check, one.install
  if type(check) == "string" and check:match("%S") then
    local ok, code, out = shell(check, 60)
    if ok then
      report.requires[#report.requires + 1] = { name = name, action = "present" }
      return true
    end
    report.requires[#report.requires + 1] = {
      name = name, action = "missing", check = check, code = code,
      output = (out or ""):sub(1, 300),
    }
  end
  if type(install) ~= "string" or not install:match("%S") then
    if host.log then
      host.log { level = "warn", text = ("整合包需要 %s，但清单没给 install 命令"):format(name) }
    end
    return false
  end
  -- 让人看见将要执行什么。
  io.stderr:write(("[bundle] 需要 %s，执行：%s\n"):format(name, install))
  local ok, code, out = shell(install, one.timeout or 3600)
  if not ok then
    report.requires[#report.requires + 1] = {
      name = name, action = "install_failed", code = code, output = (out or ""):sub(1, 400),
    }
    return false
  end
  -- 装完再验一次：装上了但 check 不通，是"装了没生效"，不能算成功。
  if type(check) == "string" and check:match("%S") then
    local again = shell(check, 60)
    report.requires[#report.requires + 1] = {
      name = name, action = again and "installed" or "installed_but_check_failed",
    }
    return again == true
  end
  report.requires[#report.requires + 1] = { name = name, action = "installed" }
  return true
end

--- 装一份整合包。返回报告：`{name, version, packs = {...}, requires = {...}, failed = n}`。
---
--- `opts.source` 是清单（路径/URL/表）；`opts.scope` 是装到哪一层（默认 global）；
--- `opts.requires = false` 可以跳过系统依赖那一段。
function M.install(opts)
  opts = type(opts) == "table" and opts or {}
  local bundle, why = M.read(opts.source)
  if not bundle then return nil, why end

  local report = {
    name = trim(bundle.name) ~= "" and trim(bundle.name) or "(未命名整合包)",
    version = trim(bundle.version),
    packs = {}, requires = {}, failed = 0,
  }

  -- 目录：只在这份清单真的需要"按名字查"时才取。
  local catalogue, catalogue_err
  for _, raw in ipairs(type(bundle.packs) == "table" and bundle.packs or {}) do
    local one = entry_of(raw)
    if one and not one.url then
      catalogue, catalogue_err = catalogue_of(bundle)
      break
    end
  end

  local ledger = need("pack.ledger")
  local installer = need("pack.install")
  if type(installer) ~= "table" or type(installer.install) ~= "function" then
    return nil, "没有 pack.install，装不了"
  end

  local installed = {}
  if type(ledger) == "table" and type(ledger.entries) == "function" then
    local ok, entries = pcall(ledger.entries, {})
    if ok and type(entries) == "table" then installed = entries end
  end

  for index, raw in ipairs(type(bundle.packs) == "table" and bundle.packs or {}) do
    local one = entry_of(raw)
    local row = { index = index, name = one and one.name or tostring(raw), action = "failed" }
    if not one or one.name == "" then
      row.why = "这一条没有名字"
      report.failed = report.failed + 1
    else
      local have = installed[one.name]
      local have_version = type(have) == "table" and have.version or nil
      if have and (one.version == nil or one.version == have_version) then
        row.action, row.version, row.why = "skipped", have_version, "已经装着同一个版本"
      else
        local entry = one
        if not entry.url then
          if not catalogue then
            row.why = ("没有 url，也没有可用的目录（%s）"):format(tostring(catalogue_err or "清单没给 catalogue"))
          else
            local found = lookup(catalogue, one.name)
            if not found then
              row.why = ("目录里没有 %q"):format(one.name)
            else
              entry = { name = one.name, version = one.version or found.version, url = found.url }
            end
          end
        end
        if entry.url then
          local got, err = installer.install { dir = entry.url, scope = opts.scope or "global" }
          if got then
            row.action, row.version = "installed", got.version
            installed[got.name or one.name] = { version = got.version }
          else
            row.why = tostring(err)
            report.failed = report.failed + 1
          end
        end
      end
    end
    report.packs[#report.packs + 1] = row
  end

  if opts.requires ~= false then
    for _, one in ipairs(type(bundle.requires) == "table" and bundle.requires or {}) do
      if type(one) == "table" then provide(one, report) end
    end
  end

  -- 记账：这份清单装了哪一批。写不进去不该让整次安装失败，但要说出来。
  --
  -- 走 `append_doc` 而不是 read→改→write：一份整合包里的包是一条条装的，装到第
  -- 五个时另一次 `ngu pack bundle` 可能正好在写同一份 bundles.json；各自读一份旧
  -- 表再整表写回，后写的那个会把前一条记录抹掉，而两边都报"装上"。
  local wrote, write_err = append_doc {
    name = report.name, version = report.version,
    installed_at = stamp(), packs = report.packs, requires = report.requires,
    scope = opts.scope or "global",
  }
  if not wrote and host.log then
    host.log { level = "warn", text = tostring(write_err) }
  end

  return report
end

--- 已经装过的整合包，最近的在前面。
function M.list()
  local doc, read_err = read_doc()
  if not doc then return {}, read_err end
  local out = {}
  for _, one in ipairs(doc.bundles) do out[#out + 1] = one end
  table.sort(out, function(a, b) return tostring(a.installed_at) > tostring(b.installed_at) end)
  return out
end

--- 把报告说成几行字。
function M.summary(report)
  local lines = {}
  if type(report) ~= "table" then return lines end
  lines[#lines + 1] = ("整合包 %s %s："):format(report.name, report.version ~= "" and report.version or "")
  for _, row in ipairs(report.packs or {}) do
    local mark = row.action == "installed" and "装上" or (row.action == "skipped" and "跳过" or "失败")
    lines[#lines + 1] = ("  %-4s %s%s"):format(mark, row.name,
      row.why and ("（" .. row.why .. "）") or "")
  end
  for _, row in ipairs(report.requires or {}) do
    lines[#lines + 1] = ("  依赖 %-4s %s"):format(
      row.action == "present" and "已有" or row.action, row.name)
  end
  return lines
end

return M
