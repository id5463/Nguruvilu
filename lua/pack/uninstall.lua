-- 停用 / 启用：在包目录里打 `.ngu-disabled`（全局），或者在
-- `<home>/sessions/<id>/disabled/<包名>` 里放一个同名文件（只这一段对话）。
-- 一个文件都不删。
--
-- # 为什么是标记而不是删目录
--
-- "不用了"和"毁掉"是两件事。包里可能有用户手改过的 soul.md、早就下好的技能；
-- 删掉之后想再用只能重新下载。标记让下次启动就不装它，删文件留给用户自己动手。
--
-- # 为什么标记是文件而不是清单里的字段
--
-- 清单是包作者写的声明，这个是用户对它的决定。分开存，用户就能在不改清单、
-- 也不让清单失效的前提下停用一个包。
--
-- # 为什么停用要分两层
--
-- 一个包里可能有只有某段对话用得上的东西（一次渗透测试的包、一次特定项目的流程）。
-- 全局停用会把别的对话一起关掉，而那正是用户没有要求的。反过来，会话层的决定也
-- 不该悄悄变成全局的：只在这段对话停用，别的对话照旧看得见。

local M = {}

-- 分层规则只有 `pack.scope` 一处。这里同样两步取：装配里已有就用那一份。
local function scope_mod()
  local module = package.loaded["pack.scope"]
  if module ~= nil then return module end
  local ok, loaded = pcall(require, "pack.scope")
  if not ok then error(("pack.uninstall: 缺 pack.scope：%s"):format(tostring(loaded)), 0) end
  return loaded
end

local MARKER = ".ngu-disabled"

-- 本版写 `ngu.index.json`，之前的包还留着这两个名字；认包不能只认新的。
local MANIFESTS = { "ngu.index.json", "ds.index.json", "dsh.index.json" }

local function trim(text)
  return (tostring(text):gsub("^%s+", ""):gsub("%s+$", ""))
end

--- 包装在哪。和 session / settings 一样按 `host.home` 拼。
local function packs_root()
  local home = host.home
  if type(home) ~= "string" or home == "" then
    return nil, "pack.uninstall: 宿主没给 host.home，不知道包装在哪"
  end
  return (home:gsub("\\", "/") .. "/packs")
end

--- 读一个目录的清单；读不出来就返回原因。
local function manifest_of(dir)
  for _, file in ipairs(MANIFESTS) do
    local path = dir .. "/" .. file
    if host.fs.exists(path) then
      local text, read_err = host.fs.read(path)
      if not text then return nil, ("读不了 %s：%s"):format(path, tostring(read_err)) end
      local decoded, decode_err = host.json_decode(text)
      if type(decoded) ~= "table" then
        return nil, ("%s 不是合法清单：%s"):format(path, tostring(decode_err))
      end
      if trim(decoded.name or "") == "" then
        return nil, ("%s 里没写 name，认不出是哪个包"):format(path)
      end
      return decoded
    end
  end
  return nil, "目录里没有清单（" .. table.concat(MANIFESTS, " / ") .. "）"
end

--- 扫包根目录，按清单认包。
---
--- 逐个读清单而不是从 `<name>-<version>` 猜目录名：包名自己就带 `-`，
--- 从目录名反推会从错误的位置切开。版本也有三种写法（本版 `versionId`、
--- manifest 模块转出的 `version`、更旧的 `version_id`），这里一并认。
local function scan(root)
  local entries, list_err = host.fs.list(root)
  if not entries then
    return nil, ("pack.uninstall: 读不了 %s：%s"):format(root, tostring(list_err))
  end
  local found, broken = {}, {}
  for _, entry in ipairs(entries) do
    if entry.is_dir then
      local dir = root .. "/" .. entry.name
      local manifest, why = manifest_of(dir)
      if manifest then
        found[#found + 1] = { name = trim(manifest.name), dir = dir, version = trim(
          manifest.version or manifest.versionId or manifest.version_id or "") }
      else
        broken[#broken + 1] = ("%s：%s"):format(entry.name, why)
      end
    end
  end
  return { packs = found, broken = broken }
end

--- 把 `name` 或 `name@version` 定到一个目录上。
local function locate(packs, id)
  local name, version = id:match("^(.-)@(.+)$")
  name = trim(name or id)
  version = version and trim(version)

  local hits, labels = {}, {}
  for _, pack in ipairs(packs) do
    labels[#labels + 1] = ("%s@%s"):format(pack.name, pack.version)
    if pack.name == name and (version == nil or pack.version == version) then
      hits[#hits + 1] = pack
    end
  end

  if #hits == 1 then return hits[1] end
  if #hits == 0 then
    if #packs == 0 then return nil, ("没有装 %s，一个包都没有"):format(id) end
    return nil, ("没有装 %s。已装的有：%s"):format(id, table.concat(labels, ", "))
  end

  -- 同名多版本时不猜：猜错就是卸载了另一个版本，而调用方以为成功。
  -- 报目录名而不是版本号：手工拷进来的目录会出现两个同版本的包（真机上有一份
  -- 清单里 versionId 还是错的），那时按版本指定永远定不到唯一一个。
  local dirs = {}
  for _, pack in ipairs(hits) do dirs[#dirs + 1] = pack.dir:match("([^/]+)$") end
  return nil, ("%s 匹配到 %d 个目录（%s），写 %s@<版本> 指定一个"):format(
    name, #hits, table.concat(dirs, ", "), name)
end

--- 打标记。已经有标记也算成功：重复卸载是幂等的，不是错误。
local function disable(pack)
  local marker = pack.dir .. "/" .. MARKER
  if host.fs.exists(marker) then return true end
  local wrote, write_err = host.fs.write(marker,
    ("unloaded %s@%s; files kept.\n"):format(pack.name, pack.version))
  if not wrote then
    return nil, ("pack.uninstall: 写不了 %s：%s"):format(marker, tostring(write_err))
  end
  return true
end

-- 撤掉全局标记。重装（`pack.install`）走的是另一条路，但"启用"这件事必须有个入口：
-- 停用是决定，启用同样是决定，只做一半的系统里用户只能去手删文件。
local function enable(pack)
  local marker = pack.dir .. "/" .. MARKER
  if not host.fs.exists(marker) then return true end
  local removed, remove_err = host.fs.remove(marker)
  if not removed then
    return nil, ("pack.uninstall: 删不了 %s：%s"):format(marker, tostring(remove_err))
  end
  return true
end

-- 找到包目录：先按 `<home>/packs` 扫清单，扫不到就用账本里记的 dir（会话层装进去的
-- 包仍然落在同一个 packs 目录，但账本里那条记录永远知道它在哪）。
local function find(id, opts)
  local root, root_err = packs_root()
  if not root then return nil, root_err end

  local found = { packs = {}, broken = {} }
  if host.fs.exists(root) then
    local scanned, scan_err = scan(root)
    if not scanned then return nil, scan_err end
    found = scanned
  end
  local pack, why = locate(found.packs, id)
  if pack then return pack end

  local ledger = package.loaded["pack.ledger"]
  if type(ledger) == "table" and type(ledger.entries) == "function" then
    local ok, entries = pcall(ledger.entries, { session = opts.session })
    local name = trim(id:match("^(.-)@") or id)
    local entry = ok and type(entries) == "table" and entries[name] or nil
    if type(entry) == "table" and type(entry.dir) == "string" and entry.dir ~= "" then
      return { name = name, dir = entry.dir, version = entry.version or "" }
    end
  end

  -- 读不懂的目录看着像装了却不在任何清单里，一起说出来，否则用户只看到"没装"。
  if #found.broken > 0 then
    why = why .. "（另有读不懂的目录：" .. table.concat(found.broken, "；") .. "）"
  end
  return nil, why
end

--- 卸一个包：`{scope = "session"}` 只在这一段对话停用，`{scope = "global"}`（默认）
--- 对所有对话停用。`{enable = true}` 是反方向。
---
--- 两条路的写盘位置完全不同——全局是包目录里的一个文件，会话是会话目录里的一个文件
--- ——这使得"在 A 里停用"不可能碰到 B：B 的目录根本没被写过。
function M.uninstall(id, opts)
  if type(id) ~= "string" or trim(id) == "" then
    return nil, "pack.uninstall: 包名必须是非空字符串"
  end
  opts = type(opts) == "table" and opts or {}
  local sc = scope_mod()

  local scope = opts.scope or sc.GLOBAL
  if scope ~= sc.GLOBAL and scope ~= sc.SESSION then
    return nil, ("pack.uninstall: 认不出 scope %q，只有 global / session"):format(tostring(scope))
  end

  -- 会话层要一个会话 id；拿不到就当场说清楚，而不是悄悄退回全局——那会把一个
  -- "只影响这一段对话"的意图变成影响所有对话。
  local session = opts.session
  if scope == sc.SESSION and session == nil then
    local id, id_err = sc.session()
    session = id
    if not session then
      return nil, ("pack.uninstall: 要在会话层操作，而没有当前会话（%s）"):format(tostring(id_err))
    end
  end

  local pack, why = find(id, { session = session })
  if not pack then return nil, why end

  if scope == sc.GLOBAL then
    return opts.enable and enable(pack) or disable(pack)
  end

  local dir, dir_err = sc.disabled_dir(scope, session)
  if not dir then return nil, ("pack.uninstall: %s"):format(tostring(dir_err)) end
  if opts.enable then
    return sc.unmark(dir, pack.name)
  end
  return sc.mark(dir, pack.name)
end

--- 一段对话里停用了哪些包（会话层标记的名字）。`pack list` 之外，装载器和子代理
--- 用它决定"起不起来"，而它们不该各自去列目录。
function M.disabled_names(session)
  return scope_mod().disabled_names(session)
end

return M
