-- delegate（子代理）工具族：delegate / delegate_check / delegate_list。
--
-- # 形状
-- 1) 子代理跑在 tools.jobs 上：每次派活 = 一个后台 job（id / meta / log / exit / notify）。
--    默认后台立刻返回；job 结算后自动回传（loop 在模型收尾时追加合成消息继续，
--    或 serve 空闲时 POST /api/prompt 唤醒这个会话的新一轮）。
-- 2) 子代理会话 id 短好记：默认顺序号 1, 2, 3…；也可传 name 自起名（当会话 id；撞名自动 -2）。
--    人的对话 id（界面/入口生成的）不动。
-- 3) 子代理是完整 agent：自己的会话 jsonl、工具、回合循环；续传/再对话：
--    delegate { session = "<短号或名字>" 或 job = "job-7" 或 name = "...", task = "..." }
-- 4) 跨供应商/模型：delegate { provider = "<id>", model = "<模型名>" }；清单看 delegate_models。
-- 5) delegate_list：这个对话派过多少个子代理、分别是什么、还在跑还是结束/退出码。
--
-- # 为什么用文件 + 日志而不是管道
-- 宿主自己写着（host/proc/mod.rs:112）：回调在 Lua 阻塞期间不会触发。输出落文件再读，
-- 和 mcp.client 解决同一件事；顺带日志就是"它到底跑了什么"的证据。
--
-- # 索引文件 <home>/delegate/index.json
-- { records = { { n, id, name, job, provider, model, task, owner, started_at }, … } }

local M = {}

local LOG_KEEP = 120 -- 老 delegate/ 日志（改版前留下的）只留最近 120 个；jobs/ 的日志不动。

-- 任务里"子代理"的开场白：空白子代理会先寒暄一句，只有 --bare 才有引导语；这里直接给。
local PREAMBLE = "你是被派来执行下面这一件事的子代理：只做这件事，做完用一段话回答。不要寒暄、不要问我需要什么。\n\n"

local function trim(text)
  return (tostring(text or ""):gsub("^%s+", ""):gsub("%s+$", ""))
end

local text_util = require("text")

local function clip(value, limit)
  return text_util.clip(value, limit)
end

local function module(name)
  local found = package.loaded[name]
  if type(found) == "table" then return found end
  local ok, loaded = pcall(require, name)
  return ok and type(loaded) == "table" and loaded or nil
end

local function home_dir() return host.home or "." end
local function index_path() return home_dir() .. "/delegate/index.json" end
local function jobs_dir() return home_dir() .. "/jobs" end
local function job_log(job) return jobs_dir() .. "/" .. tostring(job) .. ".log" end

local function session_now()
  local scope = package.loaded["pack.scope"]
  if type(scope) == "table" and type(scope.session) == "function" then
    local ok, id = pcall(scope.session)
    if ok and type(id) == "string" and id ~= "" then return id end
  end
  local env = type(host.env) == "function" and host.env("NGU_SESSION") or nil
  return type(env) == "string" and env ~= "" and env or nil
end

local function index_log_path() return home_dir() .. "/delegate/index.log" end

--- 一条记录的唯一键：job 号 + 会话 id。同一次派活这两者一起由 delegate 决定，
--- 所以重放日志时用它去重（同一条被并进 index.json 两次不会变成两条）。
local function record_key(record)
  return tostring(record.job or "") .. "\0" .. tostring(record.id or "")
end

--- 读一次盘上的表（含还没并进去的追加日志）。
---
--- # 为什么索引要有一份"追加日志"
--- `delegate/index.json` 是一份**全表覆盖写**。`host.fs.write` 只保证单次写原子
--- （临时文件 + 换名），不保证"读改写"原子，而宿主也没有 CAS / 文件锁原语。
--- 于是同轮并排派两只子代理（或父会话派活时子代理自己也派活）会这样丢记录：
---   两边都读到 8 条 → A 写 9 条 → B 用自己那份 8 条写下 9 条 → A 那条凭空没了
---   （"派了但 delegate_list / 界面左栏看不到"）。
--- `host.fs.append` 是 O_APPEND 的一次 write_all：并发追加各写自己那一行，不会
--- 互相覆盖。所以每条新记录先追加到 `index.log`，再把它并进 index.json；读取方
--- 把 index.log 里还没并进去的行也算上 —— 即使两次覆盖写撞在一起，记录也在日志里
--- 等着下一次被并进去，不会永久消失。
local function load_index()
  local doc = { records = {} }
  local text = host.fs.read(index_path())
  if type(text) == "string" then
    local ok, decoded = pcall(host.json_decode, text:gsub("^\239\187\191", ""))
    if ok and type(decoded) == "table" then
      doc = decoded
      if type(doc.records) ~= "table" then doc.records = {} end
    end
  end
  -- 把追加日志里还没并进去的行并上（追加本身不依赖这份表，所以它不会丢）。
  local seen = {}
  for _, record in ipairs(doc.records) do
    if type(record) == "table" then seen[record_key(record)] = true end
  end
  local log = host.fs.read(index_log_path())
  if type(log) == "string" then
    for line in log:gmatch("[^\n]+") do
      local trimmed = line:match("^%s*(.-)%s*$")
      if trimmed:sub(1, 1) == "{" then
        local ok, record = pcall(host.json_decode, trimmed)
        if ok and type(record) == "table" and not seen[record_key(record)] then
          seen[record_key(record)] = true
          doc.records[#doc.records + 1] = record
        end
      end
    end
  end
  for index, record in ipairs(doc.records) do
    if type(record) == "table" then record.n = index end
  end
  return doc
end

--- 写一条新记录：先追加日志（不会丢）→ 再重建 index.json。
---
--- 失败语义：追加那一步失败就是真失败（整份写也会失败）；追加成功而重建失败
--- 不算失败 —— 记录已经在日志里，任何读取方（这个小内核、界面的左栏）下一次读
--- 都会把它并进来。所以返回值只报"这条已经安全落地了没有"。
local function save_index(record)
  host.fs.mkdirp(home_dir() .. "/delegate")
  local ok, line = pcall(host.json_encode, record)
  if not ok then return nil, "编码失败：" .. tostring(line) end
  if type(line) ~= "string" then return nil, "编码结果不是字符串" end
  local appended, append_err = host.fs.append(index_log_path(), line .. "\n")
  if not appended then return nil, tostring(append_err or "写不了追加日志") end

  -- 重建：把整份表写出去（load_index 会把日志里的行并进来，所以别人刚追加的也在）。
  -- 撞车时重读再写：本轮我的记录已在日志里，读回来的表必然含它。
  for _ = 1, 3 do
    local doc = load_index()
    local ok2, text = pcall(host.json_encode, doc)
    if not ok2 or type(text) ~= "string" then
      return nil, "编码失败：" .. tostring(text)
    end
    local wrote, write_err = host.fs.write(index_path(), text .. "\n")
    if not wrote then return nil, tostring(write_err or "写文件失败") end
    -- 读回核对：盘上的表里有没有我这条（别的写可能刚把它盖掉）。
    local verify = load_index()
    for _, item in ipairs(verify.records) do
      if type(item) == "table" and record_key(item) == record_key(record) then
        -- 日志**不清也不截断**：删/覆盖都可能把另一刻刚追加进来的行一起吃掉
        -- （append 与 write 走不同的文件句柄）。留着它，靠 record_key 去重 ——
        -- 每派一次活才一行（几百字节），不截断也不会长到 index.json 的量级。
        return true
      end
    end
  end
  -- 三次都没并进 index.json：记录在追加日志里，读取方仍能看到它。诚实地说一句。
  return nil, "这次没并进 index.json（并发写入），但已记在 delegate/index.log 里，读取方会看到"
end

local function id_taken(id)
  return host.fs.exists(home_dir() .. "/sessions/" .. id .. ".jsonl")
    or host.fs.exists(home_dir() .. "/sessions/" .. id .. ".running")
end

-- 会话 id 同时是文件名：不许路径分隔符/上跳/控制字符/空白，≤ 40 字节。
local function clean_name(raw)
  local name = trim(raw)
  if name == "" then return nil end
  if name:find("[/\\%c%s]") or name:find("%.%.") then return nil end
  if #name > 40 then return nil end
  return name
end

local function in_index(doc, id)
  for _, r in ipairs(doc.records) do
    if r.id == id then return true end
  end
  return false
end

-- 新子代理的会话 id：给了 name 就用它（撞名加 -2…）；没给就用最小可用的正整数。
local function alloc_id(doc, wanted)
  local base = clean_name(wanted)
  if base then
    local id, n = base, 2
    while id_taken(id) or in_index(doc, id) do
      id = base .. "-" .. n
      n = n + 1
    end
    return id, base
  end
  local n = 1
  while id_taken(tostring(n)) or in_index(doc, tostring(n)) do n = n + 1 end
  return tostring(n), nil
end

local function known_providers()
  local ids, seen = {}, {}
  local idm = module("llm.providers")
  if idm and type(idm.list) == "function" then
    for _, id in ipairs(idm.list()) do
      if not seen[id] then seen[id] = true; ids[#ids + 1] = id end
    end
  end
  local store = module("settings")
  if store and type(store.read) == "function" then
    local ok, cfg = pcall(store.read, "providers")
    if ok and type(cfg) == "table" then
      for id in pairs(cfg) do
        if type(id) == "string" and not seen[id] then seen[id] = true; ids[#ids + 1] = id end
      end
    end
  end
  table.sort(ids)
  return ids
end

local function provider_ok(provider)
  if trim(provider) == "legacy" then return true end
  local lower = trim(provider):lower()
  for _, id in ipairs(known_providers()) do
    if id:lower() == lower then return true end
  end
  return false
end

-- 按任意一个句柄在索引里找"最新的"那条记录：
--   id / name / session / job 四个参数里任意一个，和记录的 id / name / job 任意一个相等都认。
-- 以前从前往后返回第一条：delegate { session = "cleanup", task = … } 续聊后索引里有两条
-- cleanup（job-232 已结束、job-237 刚起），delegate_check { id = "cleanup" } 总是命中旧的
-- job-232 → 模型看到"已结束"就以为新任务也完了。现在从后往前找，永远拿最新一条。
local function find_record(args, doc)
  local handles = {}
  for _, key in ipairs({ "id", "name", "session", "job" }) do
    local want = trim(args[key])
    if want ~= "" then handles[#handles + 1] = want end
  end
  if #handles == 0 then return nil end
  for index = #doc.records, 1, -1 do
    local r = doc.records[index]
    for _, want in ipairs(handles) do
      if r.id == want or r.name == want or r.job == want then return r end
    end
  end
  return nil
end

-- 命令交给 jobs 的 POSIX 壳跑：一律单引号；Windows 的反斜杠换成 /（Git Bash 认）。
local function shell_quote(word)
  local text = tostring(word)
  if host.os == "windows" then text = text:gsub("\\", "/") end
  return "'" .. text:gsub("'", "'\\''") .. "'"
end

local function command_of(spec)
  local parts = { shell_quote(spec.exe) }
  for _, one in ipairs(spec.args or {}) do parts[#parts + 1] = shell_quote(one) end
  return table.concat(parts, " ")
end

-- 日志尾段读取/解析（只读尾部、跳过 thinking）：见 tools/jobread.lua。
local function jobread_module()
  local found = package.loaded["tools.jobread"]
  if type(found) == "table" then return found end
  local ok, loaded = pcall(require, "tools.jobread")
  return ok and type(loaded) == "table" and loaded or nil
end

--- 凭据掩码（唯一一份实现在 `tools.jobread.redact`，本文件只做转发 + 兜底）。
---
--- 用在哪：`delegate_list` 的"任务："、`delegate_check` 的正文/失败串，以及
--- **写索引时的 `task` 摘要**（那是 `delegate/index.json` 里唯一一段来自人话的字段，
--- 而 `/api/agents` 就是读它给的左栏；审计实测一份 `index.json` 里 `sk-` 出现 50 次
--- —— 索引会被读口反复吐出来，落盘时就抹掉比每个读口各抹一次更根本）。
---
--- 为什么 `.task` 文件（子代理真正的 prompt）**不掩**：那是子代理要喂给模型的输入，
--- 里面写 `API_KEY=sk-…` 就是让它拿这把 key 干活；掩成 `sk-FAK…7890` 等于换了一把
--- 无效凭据 —— 这不是不泄露，是把活弄坏。那份文件只留在 home 里（权限边界见 README
--- 的 home 一节），出去的路（delegate_check / delegate_list / /api/agents*）全过掩码。
local function redact_text(text)
  if type(text) ~= "string" or text == "" then return text end
  local jr = jobread_module()
  if jr and type(jr.redact) == "function" then
    local ok, masked = pcall(jr.redact, text)
    if ok and type(masked) == "string" then return masked end
  end
  return text
end

-- 老 delegate/ 目录里的日志/task/指针只留最近 keep 个（新日志都在 jobs/ 下）。
local function prune_legacy_logs(keep)
  keep = tonumber(keep) or LOG_KEEP
  local dir = home_dir() .. "/delegate"
  local entries = host.fs.list(dir)
  if type(entries) ~= "table" then return 0 end
  -- 只按文件数（子目录不占配额），否则几个目录就把"已经够多了"提前成立、反而一个也不删。
  -- index.json / index.log 不算配额、也绝不能被删：它们是索引本身（不是老日志），
  -- 删掉等于把 delegate_list 清零；index.log 一旦被删，他进程刚追加的那一行也跟着没。
  local files = {}
  for _, entry in ipairs(entries) do
    if not entry.is_dir and entry.name ~= "index.json" and entry.name ~= "index.log" then
      files[#files + 1] = entry
    end
  end
  if #files <= keep then return 0 end
  -- mtime 只到秒（host.fs.list 返回整秒）：同一秒里连派两只是常事，只比 mtime 时
  -- table.sort 的次序是不确定的 —— 那样"保留最近 120 个"可能删掉刚写的 task。
  -- 并列时按名字倒序（时间戳-NNNN.task 里名字本身含时间），保证同一份清单两次排出来一样。
  table.sort(files, function(a, b)
    local am, bm = a.mtime or 0, b.mtime or 0
    if am ~= bm then return am > bm end
    return tostring(a.name) > tostring(b.name)
  end)
  local removed = 0
  for index = keep + 1, #files do
    if host.fs.remove(dir .. "/" .. files[index].name) then removed = removed + 1 end
  end
  return removed
end

--- 派一个子任务出去。立刻返回（后台 job）。
---
--- 参数 `{ task, cwd, packs, provider, model, name, session, job }`：
---   task     整段任务（它看不到这段对话，必须自带全部背景）
---   cwd      在哪里跑（默认继承当前目录）
---   packs    它看得见哪些包："none" / "all" / 逗号分隔（默认跟父对话启用的一样：all）
---   provider 供应商 id（见 delegate_models）；不给跟当前路由
---   model    模型名；不给跟全局设置
---   name     给这个子代理起名（同时当会话 id；撞名自动 -2）
---   session  续传/再对话：子代理的会话 id（短号/名字）或 job 号
---   job      同上，用 job 号续到同一个子代理
function M.delegate(args)
  args = type(args) == "table" and args or {}
  local task = trim(args.task)
  if task == "" then return "要给 task：它看不到这段对话，任务必须自己说完整。" end

  local spawn = module("agent.spawn")
  if not spawn or type(spawn.spawn) ~= "function" then return "内核里没有 agent.spawn，派不了子任务" end
  local jobs = module("tools.jobs")
  if not jobs or type(jobs.start) ~= "function" then return "内核里没有 tools.jobs（后台作业），派不了子代理" end

  local provider = trim(args.provider)
  if provider ~= "" and not provider_ok(provider) then
    return ("不认识的供应商 %q；可用：%s（先看 delegate_models）"):format(provider, table.concat(known_providers(), ", "))
  end
  local model_name = trim(args.model)

  local doc = load_index()
  local rec = find_record(args, doc)
  local child_id
  if rec then
    child_id = rec.id
  elseif trim(args.session) ~= "" then
    child_id = trim(args.session)
  elseif trim(args.job) ~= "" then
    return ("找不到作业 %q 对应的子代理（试试 delegate_list）"):format(trim(args.job))
  else
    child_id = alloc_id(doc, trim(args.name) ~= "" and trim(args.name) or nil)
  end

  local sub_model = model_name ~= "" and model_name or nil
  local sub_provider = provider ~= "" and provider or nil
  local cwd = trim(args.cwd) ~= "" and trim(args.cwd) or nil

  -- 用哪份内核：默认自己这份 exe（agent.spawn 自己找）；认不出来才用 delegate_cli 兜底。
  local cli = nil
  local store = module("settings")
  if store and type(store.read) == "function" then
    local okv, value = pcall(store.read, "delegate_cli")
    if okv and type(value) == "string" and value ~= "" then cli = value end
  end
  local good, spec, err = pcall(spawn.spawn, {
    prompt = task, cwd = cwd, packs = args.packs, model = sub_model, provider = sub_provider, bare = false,
  })
  if not good then spec, err = nil, spec end
  if not spec and cli ~= nil then
    local ok2, made, why = pcall(spawn.spawn, {
      prompt = task, cwd = cwd, packs = args.packs, model = sub_model, provider = sub_provider,
      bare = false, exe = cli,
    })
    if ok2 then spec, err = made, why else spec, err = nil, made end
  end
  if not spec then return ("算不出启动命令：%s"):format(tostring(err)) end

  -- 把 --new-session 换成 --session <子会话 id>：
  --   id 的文件还不存在 → cli.run 用这个 id 建新会话（delegate:true 由 NGU_SUBAGENT 进 header）
  --   id 已存在 → 续传同一段子代理对话
  local fixed, task_text, given, index = {}, nil, spec.args or {}, 1
  while index <= #given do
    local one = given[index]
    if one == "--new-session" then
      fixed[#fixed + 1] = "--session"
      fixed[#fixed + 1] = child_id
      index = index + 1
    elseif one == "-p" then
      if given[index + 1] ~= nil then task_text = given[index + 1] end
      fixed[#fixed + 1] = "-p"
      fixed[#fixed + 1] = "-"
      index = index + 2
    else
      fixed[#fixed + 1] = one
      index = index + 1
    end
  end
  spec.args = fixed

  -- 任务写文件，从 stdin 喂（命令行里没有它，引号/换行不会被 shell 拆坏）。
  local stamp = tostring(os.time()) .. "-" .. tostring(math.random(1000, 9999))
  local taskfile = home_dir() .. "/delegate/" .. stamp .. ".task"
  host.fs.mkdirp(home_dir() .. "/delegate")
  host.fs.write(taskfile, PREAMBLE .. (task_text or task))
  pcall(prune_legacy_logs, LOG_KEEP)

  -- 落到后台 job 上：notify=true（结算自动回传）；owner=当前对话（session_now）。
  -- env 用 spec.env：子进程不继承 NGU_PINNED/NGU_SESSION/NGU_WORKER，且带 NGU_SUBAGENT=1 / NGU_DEPTH。
  local command = command_of(spec) .. " < " .. shell_quote(taskfile)
  local okj, started, start_err = pcall(jobs.start, {
    command = command, cwd = cwd, env = spec.env, notify = true, session = session_now(),
    -- 结算回传时用这个短标签（"子代理「cleanup」完成，退出码 0"），而不是一串带引号的启动命令。
    label = "子代理「" .. child_id .. "」",
  })
  if not okj then return "起不来子代理作业：" .. tostring(started) end
  if not started then return "起不来子代理作业：" .. tostring(start_err) end
  local job_id = type(started) == "table" and started.id or tostring(started)

  local n = #doc.records + 1
  local record = {
    n = n, id = child_id, name = rec and rec.name or child_id, job = job_id,
    provider = sub_provider or "", model = sub_model or "",
    -- 索引里的 `task` 是摘要（clip 到 300 字），只给人看/给左栏看，不拿去执行 ——
    -- 所以**写之前就抹**：`/api/agents` 就是读这份索引，落盘前抹比每个读口各抹一次
    -- 更根本（新写的记录从此干净；盘上已有的老记录靠读口那层兜住）。
    task = redact_text(clip(task, 300)), owner = session_now() or "", started_at = os.time(),
  }
  -- 索引写失败不该让这次派发看起来失败（作业已经起来了）：记一句提醒，仍把
  -- job / 会话 id 交给模型，它照样能 delegate_check / 续传。
  local saved, save_err = save_index(record)

  local lines = {
    ("已派出子代理「%s」（之后统一用 id=%s；job=%s；第 %d 次派出）"):format(child_id, child_id, job_id, n),
    ("模型：%s"):format((sub_provider and (sub_provider .. "/") or "") .. (sub_model or "（跟全局设置）")),
    ("完成会自动回传；看进度：delegate_check { id = \"" .. child_id .. "\" }；清单：delegate_list；停：job_kill { id = \"" .. job_id .. "\" }"),
    ("续聊同一只：delegate { session = \"" .. child_id .. "\", task = \"…\" }"),
  }
  if not saved then
    lines[#lines + 1] = ("注意：索引没写进去（%s）—— delegate_list 暂时看不到这条；直接用上面的 job / 会话 id。"):format(tostring(save_err))
  end
  return table.concat(lines, "\n")
end

--- 读一个子代理的进度：是否结束、退出码、尾段的工具活动、它最后说了什么。
--- 参数只需一个句柄（填进 id）：delegate 返回的 name，或 job 号（job-232）；
--- job / session / name / log 四个老参数也兼容（任意一个能定位就行）。
--- 只读日志尾段 1MB（跳过 thinking 行，不解 JSON）：60MB 的老日志也是毫秒级。
function M.delegate_check(args)
  args = type(args) == "table" and args or {}
  local doc = load_index()
  local rec = find_record(args, doc)
  local job = trim(args.job)
  local log = trim(args.log)
  if rec and type(rec.job) == "string" and rec.job ~= "" and job == "" then job = rec.job end
  -- 只有 id/name/session 且值像 job 号：也当 job 用（find_record 已按 job 匹配过）。
  if job == "" then
    local key = trim(args.id)
    if key == "" then key = trim(args.session) end
    if key == "" then key = trim(args.name) end
    if key:match("^job%-%d+$") then job = key end
  end
  if log == "" and job ~= "" then log = job_log(job) end
  if log == "" then
    -- 老路径：<home>/delegate/<id>.json 指针，或按文件名找含 id 的最新日志
    local session = trim(args.session)
    if session == "" then session = trim(args.id) end
    if session == "" then session = trim(args.name) end
    if session ~= "" then
      local pointer = host.fs.read(home_dir() .. "/delegate/" .. session .. ".json")
      if type(pointer) == "string" then
        local ok, decoded = pcall(host.json_decode, pointer)
        if ok and type(decoded) == "table" and type(decoded.log) == "string" then log = decoded.log end
      end
      if log == "" then
        local entries = host.fs.list(home_dir() .. "/delegate") or {}
        local best, best_mtime = nil, -1
        for _, entry in ipairs(entries) do
          if not entry.is_dir and entry.name:find(session, 1, true) and (entry.mtime or 0) > best_mtime then
            best, best_mtime = entry.name, entry.mtime or 0
          end
        end
        if best then log = home_dir() .. "/delegate/" .. best end
      end
    end
  end
  if log == "" then
    return "要给一个句柄：把 delegate 返回的 name（或 job 号，如 job-232）填进 id（delegate_list 能看清单）。"
  end

  local jobs = module("tools.jobs")
  local exit = nil
  if job ~= "" and jobs and type(jobs.exit_of) == "function" then
    local oke, code = pcall(jobs.exit_of, job)
    if oke then exit = code end
  end

  local head = rec
    and ("子代理 #%s「%s」（会话 %s，job %s）"):format(tostring(rec.n or "?"), tostring(rec.name or rec.id), tostring(rec.id), tostring(rec.job or job))
    or ("子代理（job %s）"):format(job ~= "" and job or "?")

  local jr = jobread_module()
  if not jr then return "内核里缺 tools.jobread，读不了日志尾段。" end
  local sum, err = jr.summary(log, { bytes = 1024 * 1024 })
  if not sum then return ("读不了 %s：%s"):format(log, tostring(err)) end

  local tail = math.tointeger(tonumber(args.tail)) or 1200
  if tail < 200 then tail = 200 end
  if tail > 8000 then tail = 8000 end
  local finished = sum.done or exit ~= nil

  local lines = {
    head,
    ("进度：%s"):format(finished
      and (exit ~= nil and ("已结束（退出码 %s）"):format(tostring(exit)) or "已结束")
      or "还在跑（只读了日志尾段 1MB）"),
    ("会话：%s"):format(tostring(sum.session or (rec and rec.id) or args.session or args.id or "?")),
  }
  local recent = ("尾段里：工具调用 %d 次"):format(sum.tools)
  if sum.last_tool then recent = recent .. ("，最近的工具 %s"):format(tostring(sum.last_tool)) end
  if sum.steps ~= nil then
    recent = recent .. ("；最近一轮 %s 步 / %s 次工具"):format(tostring(sum.steps), tostring(sum.calls))
  end
  if sum.thinking > 0 and sum.answer == "" then
    recent = recent .. ("；尾段只有思考事件 %d 条（还没正文）"):format(sum.thinking)
  end
  lines[#lines + 1] = recent
  if sum.failure then lines[#lines + 1] = ("失败：%s"):format(sum.failure) end
  if sum.answer ~= "" then
    local answer = sum.answer
    if #answer > tail then answer = "…" .. text_util.tail(answer, tail) end
    lines[#lines + 1] = "它最后的回答（末尾）："
    lines[#lines + 1] = answer
  elseif not finished then
    lines[#lines + 1] = "还没有正文；等自动回传，或稍后再 delegate_check。"
  end
  -- 出口再抹一遍（幂等）：`sum` 里的 answer/failure 已抹过，但 `head`/`session`
  -- 这些来自索引与参数，同样可能带凭据串 —— 这是最后一道。
  return redact_text(table.concat(lines, "\n"))
end

--- 这个对话派过多少个子代理、分别是什么、还在跑还是结束。
--- 参数 `{ all? }`：不带 all 只看当前对话派出去的。
function M.delegate_list(args)
  args = type(args) == "table" and args or {}
  local doc = load_index()
  local mine = session_now()
  local show_all = args.all == true
  local rows = {}
  for _, r in ipairs(doc.records) do
    if show_all or type(r.owner) ~= "string" or r.owner == "" or mine == nil or r.owner == mine then
      rows[#rows + 1] = r
    end
  end
  if #rows == 0 then return "这个对话还没有派过子代理。" end

  local jobs = module("tools.jobs")
  local running = 0
  local lines = {}
  for _, r in ipairs(rows) do
    local code, meta = nil, nil
    if jobs then
      if type(jobs.exit_of) == "function" then
        local oke, c = pcall(jobs.exit_of, r.job)
        if oke then code = c end
      end
      if type(jobs.meta_of) == "function" then
        local okm, mm = pcall(jobs.meta_of, r.job)
        if okm then meta = mm end
      end
    end
    local state
    if code ~= nil then
      state = ("done（退出码 %s）"):format(tostring(code))
    elseif meta and type(meta.pid) == "number" and host.proc.alive(meta.pid) then
      state = "running"
      running = running + 1
    else
      state = "ended（没有退出码）"
    end
    lines[#lines + 1] = ("#%s %s  会话=%s  job=%s  %s"):format(
      tostring(r.n or "?"), tostring(r.name or r.id), tostring(r.id), tostring(r.job or "?"), state)
    local who = {}
    if type(r.provider) == "string" and r.provider ~= "" then who[#who + 1] = r.provider end
    if type(r.model) == "string" and r.model ~= "" then who[#who + 1] = r.model end
    lines[#lines + 1] = ("    模型：%s  开始：%s"):format(
      #who > 0 and table.concat(who, "/") or "（跟全局设置）",
      tostring(os.date("%m-%d %H:%M", tonumber(r.started_at) or os.time())))
    -- 盘上的老索引可能有没掩过的 `task`（这一版之前写的）→ 读口再抹一遍（幂等）。
    lines[#lines + 1] = "    任务：" .. clip(redact_text(r.task or ""), 100)
  end
  return ("这个对话派过 %d 个子代理（%d 个还在跑）：\n%s\n（看某一只的进度/最后回答：delegate_check { id = \"<name>\" }）"):format(#rows, running, redact_text(table.concat(lines, "\n")))
end

M.prune_logs = prune_legacy_logs
return M
