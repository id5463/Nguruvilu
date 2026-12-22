-- 命令行入口：把内核装配成能跑一轮的东西，然后把参数交给 cli.run。
--
-- init.lua 只负责"把模块都 require 进来"，它不知道一次对话需要什么。
-- 需要哪些依赖、按什么顺序接线，是命令行这个场景的事。

local M = {}

-- 这一份进程代表哪个对话（`--serve :port --session <id>`）。
-- 必须在 M.publish 之前声明：Lua 的 local 只对它之后定义的函数可见，
-- 放后面的话 publish 里读到的是 nil —— 实测"钉住的进程还是列出全部会话"。
local pinned_session = nil

-- 这两个函数必须定义在 handle_prompt **之前**：Lua 的 local 只对它之后定义的函数可见。
-- 第一次写的时候它们落在 handle_prompt 后面，relay_to_front 在那处就是 nil ——
-- 工作进程的事件一条也没送回前端，而表面上一切正常。
local function need(name)
  local module = package.loaded[name]
  if module == nil then
    local ok, loaded = pcall(require, name)
    if not ok then
      error(("cli.main: 内核缺少模块 %q"):format(name), 0)
    end
    module = loaded
  end
  return module
end

--- 取开头 count 个**字符**（不是字节）。终端打印用。
---
--- 中文一个字三字节，`text:sub(1, 60)` 会把第 20 个字劈成两半 —— 终端上留一个
--- 乱码字（实测 `ngu sessions` 每一行末尾都有）。`utf8.len` 解不开的值（外面写坏
--- 的字节）退回按字节切，别让打印自己崩。
local function utf8_head(text, count)
  local chars = utf8.len(text)
  if not chars then return text:sub(1, count) end
  if chars <= count then return text end
  local stop = utf8.offset(text, count + 1)
  return stop and text:sub(1, stop - 1) or text
end

--- 安全编码：`host.json_encode` 在两种情况下**抛错**而不是返回 nil —— 值里有
--- 非法 UTF-8（模型/工具输出里按字节切开的半个汉字），或者值里有它编不了的
--- 类型。两者都是外面来的数据，不是"程序写错了"。
---
--- 注意 `pcall(host.emit, host.json_encode(event))` 这种写法**挡不住**：json_encode
--- 是实参，在 pcall 调之前就已经算完了 —— 那一抛就是一个栈回溯，`--serve` 直接
--- 退出。事件流、任务回传、`--json` 的 stdout 都会拿到模型/工具的原样文本，
--- 所以每一条路都先过这里。
---
--- 编不出来时返回一份**能编的替身**（只剩 ev 和一条 encoder_error），而不是 nil：
--- 调用方拿到的仍是一条合法 JSON 行，界面能看到"这条事件丢了"，而不是整条流断。
local function safe_encode(value)
  local ok, text = pcall(host.json_encode, value)
  if ok and type(text) == "string" then return text end
  local ev = type(value) == "table" and type(value.ev) == "string" and value.ev or "?"
  local first = tostring(text):match("^(.-)\n") or tostring(text)
  local made, fallback = pcall(host.json_encode, { ev = ev, encoder_error = first })
  return made and type(fallback) == "string" and fallback or "{}"
end

--- 最近一次「读设置失败」的原因（`settings.load` 抛出的那段人话）。nil = 这一轮读到了。
---
--- 为什么要有这个字段：`settings.load` 遇坏文件是 `error`（文件存在但解析不了是
--- 错误 —— 调用方紧接着要写，拿默认值去写会毁掉用户能救回来的那份）。而
--- `--serve` 的主循环以前在 pcall 之外调 `settings_for`，一抛整进程退（实测：
--- 一份截断的 settings.json 让服务在 3 秒内消失、端口空掉）。
--- 现在这条失败被记下来：进程继续跑、界面能问出原因、盘上那份一个字不动。
M.settings_error = nil

-- 同一句话只打一次 stderr。--serve 的主循环每 0.5 秒问一次设置，一份一直坏着的
-- 文件会把同一段话说几百遍 —— 真正的线索被自己的重复埋掉，日志也很快滚没。
-- 键是"哪一类错"（固定的短标签），值是那句话本身：答案变了就照打。
local last_reported = {}
local function report_once(what, message)
  local text = tostring(message):gsub("%s+$", "")
  if last_reported[what] == text then return end
  last_reported[what] = text
  io.stderr:write(what, "：", text, "\n")
end

local function settings_for(flags)
  local settings = need("settings")
  -- **必须 pcall**：`settings.load` 对坏文件是 error，不是返回 nil, err。
  --
  -- 失败时的语义是"设置坏了就是坏了，但服务不该陪葬"：
  --   · 内存里那一层**保持上一份** —— `settings.load` 只在解析成功后才替换内部
  --     的 file，所以这里读到的还是上一次成功 load 的那份（对应 settings.lua 里
  --     "先把盘上那份解析出来，成功了才替换内存里的状态"那条注释）；
  --   · 盘上那份**一个字都没动**：这次失败不触发任何写路径（settings.write 自己
  --     还会再拒一次：解析不了就一直拒绝覆盖）；
  --   · 原因记进 M.settings_error，调用方打一行 / 界面上一行说明；
  --   · 进程继续跑（一次性命令除外：`M.run` 会照着这个字段退 1）。
  local loaded_ok, load_err = pcall(settings.load, host.home)
  if loaded_ok then
    M.settings_error = nil
  else
    -- 去掉 "…/settings.lua:571: " 这段位置前缀，剩下的就是 settings.explain 的人话。
    M.settings_error = tostring(load_err):gsub("^.-:%d+: ", ""):gsub("%s+$", "")
  end

  local overrides = {
    model = flags.model or host.env("NGU_MODEL"),
    base_url = flags.base_url or host.env("NGU_BASE_URL"),
    -- `--api-key` 在 `cli/args.lua` 里落进 `flags.api_key`，而这里以前只读
    -- `flags.key`：那个键根本没有旗子会写，于是 `--api-key` 被静默丢掉。
    api_key = flags.key or flags.api_key or host.env("NGU_API_KEY")
      or host.env("OPENAI_API_KEY"),
  }
  if not overrides.api_key then
    overrides.api_key = settings.read("api_key")
  end

  -- 命令行层（本进程级）只影响 route()：--provider 以前只解析、没人读；--model 也会被
  -- route.model 盖掉。现在 provider/model/base_url/api_key 全部经 settings.run_overrides
  -- 压到会话覆盖与全局 route 之上。
  if type(settings.run_overrides) == "function" then
    local provider = flags.provider or host.env("NGU_PROVIDER")
    local top_model = flags.model or host.env("NGU_MODEL")
    local top_base = flags.base_url or host.env("NGU_BASE_URL")
    local top_key = flags.key or flags.api_key or host.env("NGU_API_KEY") or host.env("OPENAI_API_KEY")
    pcall(settings.run_overrides, {
      provider = type(provider) == "string" and provider ~= "" and provider or nil,
      model = type(top_model) == "string" and top_model ~= "" and top_model or nil,
      base_url = type(top_base) == "string" and top_base ~= "" and top_base or nil,
      api_key = type(top_key) == "string" and top_key ~= "" and top_key or nil,
    })
  end

  -- 子代理步数上限：内核契约没有 max_steps（预算属于包），不再用 NGU_SUBAGENT_MAX_STEPS。

  return function(key)
    local given = overrides[key]
    if given ~= nil then
      return given
    end
    return settings.read(key)
  end
end

--- 当前是哪一段对话。包的分层（`pack.scope`）靠它决定读哪一层的账本。
-- 本轮的会话 id。`--new-session` 明确要新的一份时，忽略 `--session`。
---
--- 为什么这条要有：`--session` 和 `--new-session` 同时给的语义是"别续那个，
--- 给我一个新的"。以前后者完全不读，于是用户以为自己在开新会话，实际在往旧会话里写。
local function session_id()
  local scope = package.loaded["pack.scope"]
  if type(scope) == "table" and type(scope.session) == "function" then
    local ok, id = pcall(scope.session)
    if ok and type(id) == "string" then return id end
  end
  local env = type(host.env) == "function" and host.env("NGU_SESSION") or nil
  -- 空串不算会话 id（环境变量被清成 "" 的时候）—— 否则下游会报"会话 id 必须非空"。
  return type(env) == "string" and env ~= "" and env or nil
end

--- 这段对话看得见哪些包：`--packs none|all|a,b`，`--bare` 等于 none。
---
--- # 为什么必须读它
---
--- `--packs` / `--bare` 在 `cli/args.lua` 里一直被解析、却从来没人读过，于是
--- `agent.spawn` 和 v2-delegate 传给子进程的 `--bare --packs none` 完全无效：
--- 子代理会连带父进程装配的所有包一起起一遍。这是"派出去一个干净的子代理"
--- 这件事一直不成立的原因。
local function packs_of(flags)
  if flags.bare then return "none" end
  local raw = flags.packs
  if type(raw) == "table" then raw = raw[#raw] end
  if type(raw) ~= "string" then return "all" end
  raw = raw:gsub("^%s+", ""):gsub("%s+$", "")
  if raw == "" or raw == "all" then return "all" end
  if raw == "none" then return "none" end
  local list = {}
  for name in raw:gmatch("[^,]+") do
    list[#list + 1] = (name:gsub("^%s+", ""):gsub("%s+$", ""))
  end
  return #list > 0 and list or "all"
end

--- 工具表：基础工具（read/write/edit/bash/read_skill）+ 包里装的工具。
---
--- 冻结在回合开头（契约 §2）：中途换表会让模型已经看到的调用对不上号。
--- 必须放进 `package.loaded`，因为 `cli.run` 按名字从那里取——两处不是同一个
--- 对象的话，模型会看到一个空工具表，而且不会有任何报错。
--- `session` 决定"这个对话装载哪几个包"：它是 sessions/<id>/settings.json 里的
--- packs 数组，装载器会读它。不传就按全局（只排掉停用的）。
local function tools_for(flags, for_session)
  local registry = need("tools.registry")
  if type(registry.reset) == "function" then
    registry.reset()
  end
  for _, def in ipairs(need("tools.builtin").all()) do
    registry.register(def)
  end

  -- 装着的包把工具挂到同一张表上。接不上就说出来：装了包却看不到工具，是包装
  -- 系统里最贵的那种静默失败（实测过：26 个包目录躺着、模型一个包工具都没有）。
  local mode = packs_of(flags or {})
  -- 这一轮"包技能"的范围：read_skill 只看 state（工具拿不到 flags），所以把 mode 也记在 state 里。
  local state_mod = package.loaded["state"]
  if type(state_mod) == "table" and type(state_mod.write) == "function" then
    pcall(state_mod.write, "packs.mode", type(mode) == "table" and mode or tostring(mode))
  end
  if mode ~= "none" and package.loaded["pack.load"] then
    local ok, report = pcall(package.loaded["pack.load"].load, {
      registry = registry,
          session = for_session or session_id(),
      only = type(mode) == "table" and mode or nil,
    })
    if not ok then
      io.stderr:write("[packs] 装载失败：" .. tostring(report) .. "\n")
    elseif type(report) == "table" then
      for _, line in ipairs(package.loaded["pack.load"].summary(report)) do
        io.stderr:write(line .. "\n")
      end
    end
  end

  package.loaded["tools"] = registry
  return registry
end

local function system_for(get, flags)
  -- `--system` 直接顶掉`soul`/`look` 那些拼出来的东西：调提示词时不该还要去改设置。
  local override = type(flags) == "table" and flags.system
  if type(override) == "string" and override:match("%S") then return override end

  local parts = {}
  local soul = get("soul")
  if type(soul) == "string" and soul ~= "" then
    parts[#parts + 1] = soul
  end
  parts[#parts + 1] = "你可以调用工具来读写文件、执行命令。用最小必要的工具完成任务。"
  parts[#parts + 1] = "子代理（delegate）：先用 delegate_models 看可用的供应商与模型调用名（model= 要填调用名，不是展示名）；delegate 派到后台 job 上，完成会自动回传；delegate_list 看派过哪些子代理。"
  parts[#parts + 1] = "翻旧记录（history）：压缩/剪枝只改当前视图，原文都还在会话文件里 —— grep 找被压掉的细节，at+offset+chars 分片读一条长消息；每条标出 当前可见/已剪短/已被压缩或省略。"

  -- 技能清单挂在这里而不是 `context.build`：真正发出去的系统提示是这条路径拼的
  -- （cli.run → agent.loop → llm.stream 的 `system`），`context.build` 目前没有
  -- 调用方。写进没人读的地方，技能会一直是"装了但不进提示词"。
  --
  -- 只放 name + description：正文由模型用 `read_skill` 按需读（渐进披露第二级）。
  local scanned, scan = {}, need("skills.scan")
  if type(scan) == "table" and type(scan.scan) == "function" then
    -- 技能清单按**这一段对话**的包分层算（会话白名单 / 停用 / --packs none）：
    -- 以前无条件扫 home/packs，停用包和别的会话的包技能全进提示词（实测 15 个）。
    local ok, list = pcall(scan.scan, type(scan.roots_for) == "function"
      and scan.roots_for({ session = session_id(), mode = packs_of(flags or {}) })
      or (type(scan.roots) == "function" and scan.roots() or {}))
    if ok and type(list) == "table" then scanned = list end
  end
  local section = need("skills.prompt").render(scanned)
  if section then
    parts[#parts + 1] = section
  end
  local text = table.concat(parts, "\n\n")

  -- 包可以整段改写系统提示词：`dispatch` 上有一条 `system.prompt` 就用它的返回值。
  -- 人格、注入、语言约束这三件事在旧版都走这条路，v2 里拼提示词的地方只有这里，
  -- 所以钩子也只挂这里。
  local dispatch = package.loaded["dispatch"]
  if type(dispatch) == "table" and type(dispatch.has) == "function"
    and dispatch.has("system.prompt") and type(dispatch.call) == "function" then
    local ok, replaced = pcall(dispatch.call, "system.prompt", { text = text, get = get })
    if ok and type(replaced) == "string" and replaced ~= "" then
      return replaced
    end
  end
  return text
end

--- 开一个窗口，里面是 loopback 上的界面。
---
--- # 两件事必须同时进行
---
--- 窗口的事件循环要占着主线程，而内核这边只有主线程能碰 Lua。所以对话循环
--- 不能"在窗口之前跑完"，也不能"在另一个线程上跑"——它得在窗口的事件之间
--- 往前走。`host.window` 每 16 毫秒叫一次 `tick`，那就是它的时间片。
---
--- 一次 `tick` 只做一件小事：队列里有活就取一个出来跑，没有就立刻返回。
--- 跑一轮对话可能要几十秒，那期间的 `tick` 会重入——所以用 `busy` 挡住，
--- 不然同一个会话会被跑两遍。
function M.window(flags)
  -- `--window <url>`：这个对话已经由**别的进程**（别的端口）在服务，这里只要开个
  -- 窗口指过去。桌面端"一个对话一个窗口"就是这么来的 —— 窗口是一个显示器，
  -- 不是第二个内核。
  if type(flags.window) == "string" and flags.window ~= "" then
    local url = flags.window
    if not url:match("^https?://") then url = "http://" .. url end
    if type(host.window) ~= "function" then
      io.stderr:write("这份二进制没有编译窗口模式；直接打开 " .. url .. "\n")
      return 1
    end
    host.window(url, "Nguruvilu v2")
    -- host.window 是**非阻塞**的（窗口跑在后台线程）。这里必须等它关掉，
    -- 否则主线程一 return 进程就退出，窗口跟着没了（表现为"一闪就没了、exit=0"）。
    if type(host.window_alive) == "function" then
      while host.window_alive() do host.sleep(100) end
    end
    return 0
  end

  -- 窗口**不再钉住**会话：它是壳（大前端），不是某个对话的进程。
  --
  -- 钉住的时候 `/` 给的是对话界面而不是壳页，于是桌面走的还是老的"一页装所有对话"：
  -- 切对话 = 重拉 + 换数组，旧的那些毛病（切走就看着停了/不显示）全在那儿。
  --
  -- 现在窗口和服务器入口是一回事：`/` 是壳，每个对话是它自己的 iframe `/c/<id>/`，
  -- 那个对话自己起进程（`worker::ensure`）。`--session <id>` 只用来决定开哪个标签。
  pinned_session = nil

  -- 端口必须稳定：界面的 localStorage / 地址栏 hash 是**按 origin** 存的。
  -- 用 :0 让内核每次挑随机端口的话，每次开窗口都是新 origin —— "记住上次那个会话"
  -- 永远失效，表现就是"一开就丢对话"。
  local wanted = type(flags.port) == "number" and flags.port
    or tonumber(flags.port or "") or 8765
  -- 端口顺延：**必须 pcall**。host.serve 在端口被占用时是抛错（os error 10048），
  -- 不是返回 nil —— 之前这里没包 pcall，于是"开第二个对话"直接把进程崩掉
  -- （实测：第二份窗口 stderr = binding 127.0.0.1:8765 ... 10048）。
  local port = nil
  local last_error = nil
  for _, candidate in ipairs({ wanted, wanted + 1, wanted + 2, wanted + 3, 0 }) do
    local ok, got = pcall(host.serve, { addr = ("127.0.0.1:%d"):format(candidate), dist = flags.dist or "ui/dist" })
    if ok and got then
      port = got
      if candidate ~= wanted then
        io.stderr:write(("[ui] 端口 %d 被占用，改用 %d\n"):format(wanted, port))
      end
      break
    end
    last_error = got
  end
  if not port then
    io.stderr:write("cli.main: 起不了 HTTP 服务：" .. tostring(last_error))
    io.stderr:write("\n")
    return 1
  end

  -- 启动时先发一次：第一个打开页面的人不该看到空列表。
  M.publish()
  M.publish_packs()
  M.publish_settings()
  M.publish_installed()

  -- 入口地址写进本进程环境：将来起的工作进程继承它，状态一变就 POST
  -- /api/internal/changed（触发式），入口据此重推清单 + emit sessions.changed。
  -- 已经有一个入口地址（继承了）就不覆盖：窗口进程可能是被别的入口拉起来的。
  if type(host.setenv) == "function"
    and (type(host.env) ~= "function" or (host.env("NGU_ENTRY_URL") or "") == "") then
    pcall(host.setenv, "NGU_ENTRY_URL", ("http://127.0.0.1:%d"):format(port))
  end

  -- 窗口在自己的线程里起，主线程立刻回来推对话循环。
  --
  -- 以前这里把整段循环交给窗口事件循环里的一个回调（tick），而那个回调实测从没被
  -- 调到过 —— 表现是窗口能打开、界面能点，但发出去的消息永远停在队列里。现在
  -- 主线程自己取消息、跑一轮，和 --serve 那条验过的路一模一样；窗口关掉时
  -- host.window_alive() 变假，循环收摊。
  local target = ("http://127.0.0.1:%d/"):format(port)
  if type(flags.session) == "string" and flags.session ~= "" then
    -- 会话 id 写进 URL：多个窗口各开各的端口，origin 不同；只靠 localStorage 会互相
    -- 覆盖。地址里带 #s=<id> 之后，每个窗口都记得自己那一条对话。
    target = target .. "#s=" .. flags.session
  end
  -- 窗口模式是**入口**，不是"自成一体"：
  --
  -- 之前这里设了 NGU_SELF_CONTAINED=1，想让桌面别派生进程 —— 结果每个对话的回合
  -- 都排队在这一个进程里：并发没了、每个对话点名的包也不生效（装载只在进程
  -- 启动时做一次）。而真正的病根是"打开一个对话就派生一个进程"（那是 opens，
  -- 不是 send），已改成只在**发消息**时起。
  host.window(target, "Nguruvilu v2")

  while host.window_alive and host.window_alive() do
    M.drain_settings(0)
    M.drain_packs(0)
    -- 事件触发：工作进程/自己那一轮 POST 来的脏位 → 重推清单 + emit 事件。
    if type(host.sessions_dirty) == "function" and host.sessions_dirty() then
      M.publish()
      if type(host.emit) == "function" then
        pcall(host.emit, host.json_encode({ ev = "sessions.changed" }))
      end
    end
    local ok, err = pcall(M.handle_prompt, flags, 500)
    if not ok then
      io.stderr:write("cli.main: 这一轮出错: " .. tostring(err) .. "\n")
    end
  end

  return 0
end

--- 设置里允许在界面上改的键。
---
--- 白名单而不是"把整个文件发出去"：设置文件里可能有别人塞进来的键（包层的、
--- 手写的），界面保存时会把整份 POST 回来 —— 没有白名单的话，一次保存就把
--- 不认识的键一起抹掉了。
-- 哪些键是数字、以及它们的最小值。写错了就是写错，不做"猜你想说的是几"。
--
-- 这张表以前是**死代码**（定义之后 0 处引用，第二轮复测点出来的）：数字键的取值范围
-- 只有前端 `Settings.tsx` 的 `min` 在拦，而界面能绕开（手写 settings.json、
-- `ngu config set estimate_ascii_per_token 0`、别的进程/旧版本写的文件）。
-- 实测 `estimate_ascii_per_token = 0` → `estimate.text("abcdefgh") = inf`：估算变
-- inf 之后"该不该压"永远为真、摘要后又永远 after>=before 拒绝应用 —— 一条设置
-- 把压缩卡死。所以这里给每条数字键一个**下限**，写入路径按它拒。
-- （读侧也有一层回落，见 settings.lua 的 MIN_VALUE —— 文件是手改的那条路只有
-- 读侧挡得住。）
local NUMERIC = {
  -- 窗口/输出：`lua/window.lua:28` 的 MIN_PLAUSIBLE = 1000 是内核收数的下限。
  context_window = 1000,
  max_output_tokens = 1,
  fallback_context_window = 1000,
  -- `agent/loop.lua:721` 用 `math.min(percent, 95)`：写 0 或负数等于"永远不压"。
  compact_percent = 1,
  compact_min_summarize = 1,
  compact_chunk_tokens = 800,
  compact_keep_recent = 0,
  compact_keep_tokens = 0,
  compact_max_facts = 0,
  -- 除数：`<= 0` 会算出 inf / 负数（判据在 numeric_ok 里单列：只拒 0 及以下，
  -- 0.5 是"一个 ASCII 字符算 2 token"的合法用法）。
  estimate_ascii_per_token = 0,
  -- 固定开销：负数等于替模型减 token。
  estimate_per_message = 0,
  max_steps = 1,
  tool_timeout_secs = 1,
  subagent_max_depth = 1,
  -- `plugin_timeout_secs` / `subagent_wall_secs` / `job_wait_secs` **不在表里**：
  -- 代码里 0 是"不设上限 / 不等"（见 plugin/protocol.lua 的 `timeout_of` 与
  -- job_tools.lua 的 `≤0 就是 0`）。给它们设下限 = 把一个有意的开关禁掉。
  mcp_timeout_secs = 1,
  download_timeout_secs = 1,
  pack_copy_timeout_secs = 1,
  stream_idle_secs = 1,
  llm_retry_times = 0,        -- 0 = 不重试（agent/loop.lua 注释里写明的）
  session_list_count = 1,
  session_open_radius = 0,
  image_compress_over_kb = 0,
  image_max_side = 1,
  image_jpeg_quality = 1,
}

--- 这个数字键的取值合不合法。返回 true | false, 说明。
---
--- 只看顶层键名（`tool_output.head_chars` 这类嵌套的数字不在这里判：它们各自有
--- 消费方的夹取）。只判"下限 + 是不是有限数"：0.5 个字符一 token 是合法的
--- （`estimate_ascii_per_token` 写 0.5 实测得 16，界面也允许小数）。
local function numeric_ok(key, value)
  local floor = NUMERIC[key]
  if floor == nil then return true end
  local number = tonumber(value)
  if not number then
    return false, ("%s: 需要数字，收到 %s"):format(key, tostring(value))
  end
  if number ~= number or number == math.huge or number == -math.huge then
    return false, ("%s: 不是有限的数（%s）"):format(key, tostring(value))
  end
  -- `estimate_ascii_per_token` 的边界是"**大于 0**"（0 会让估算算出 inf），
  -- 不是"不小于 1"：0.5 是合法用法（估高一点）。
  if key == "estimate_ascii_per_token" then
    if number <= 0 then
      return false, ("%s: 必须大于 0（收到 %s）—— 0 会让 token 估算算出 inf"):format(
        key, tostring(value))
    end
    return true
  end
  if number < floor then
    return false, ("%s: 不能小于 %s（收到 %s）"):format(key, tostring(floor), tostring(value))
  end
  return true
end

--- 把生效中的设置推给 HTTP 线程（界面读它）。
---
--- api_key 只报"有没有"和一个掩码：界面不需要真值，而把它发到浏览器就等于
--- 把它写进任何一个打开的开发者工具里。
function M.publish_settings()
  local store = package.loaded["settings"]
  if type(store) ~= "table" or type(store.path) ~= "function" then return end

  -- JSON 编码的**失败是抛错**（不是返回 nil）：一个含非法 UTF-8 的串（比如按字节
  -- 切开的密钥掩码）会让 `host.json_encode` error，而这里以前是裸调 —— 那一抛会
  -- 掉整条 drain_settings 路，`--serve` 进程直接退出（实测：密钥里带中文 →
  -- `deserialize error: invalid type: byte array` + 栈回溯，服务没了）。
  -- 推快照是"尽力而为"的事：编不出来宁可推一份只有说明的快照，也不能让界面
  -- 和整个服务一起死。
  local function encode_out(value)
    local ok, text = pcall(host.json_encode, value)
    if ok and type(text) == "string" then return text, nil end
    local first = tostring(text):match("^(.-)\n") or tostring(text)
    return nil, first
  end

  -- 空数组 vs 空对象：`host.json_encode` 把 Lua 的空表一律编成 `{}`，而前端把
  -- `model_options` / `model_catalog` / `providers` 当数组读（`?? []` 兜不住 `{}`：
  -- `{}.map` 不是函数）。解码出来的 `[]` 带着宿主的数组标记，重新编码仍是 `[]`
  -- （实测 `json_encode({m = json_decode("[]")})` → `{"m":[]}`），所以拿它当
  -- "空数组"的哨兵。同一个表在多个字段上复用是安全的（实测验过）。
  local EMPTY_ARRAY = host.json_decode("[]")
  local function as_array(list)
    if type(list) ~= "table" or #list == 0 then return EMPTY_ARRAY end
    return list
  end

  -- 先确保真读过盘：工作进程刚起、还没走过 settings_for 时，store.route(nil) 读到的
  -- 全是默认值（model=deepseek-v4.1-flash、base_url=""），推上去就是个假的当前路由，
  -- 而且 /models 清单会按空 base_url 查成空。
  --
  -- 这次 load 是**尽力而为**（失败就按内存里上一份继续），但 `M.settings_error`
  -- 要跟着更新 —— 否则文件修好之后快照里那句"读不了设置"还挂着（实测：把
  -- settings.json 改回合法内容、等了一轮，页面拿到的 settings_error 仍是旧的）。
  if type(store.load) == "function" then
    local loaded_ok, load_err = pcall(store.load, host.home)
    if loaded_ok then
      M.settings_error = nil
    else
      M.settings_error = tostring(load_err):gsub("^.-:%d+: ", ""):gsub("%s+$", "")
    end
  end

  -- 发**文件那一层**（含嵌套），不是合并后的值：设置页编辑的就是这个文件，
  -- 合并结果里混着包层和命令行层的覆盖，照着它显示会让人"改完发现没生效"。
  local layer = {}
  local text = host.fs.read(store.path())
  if type(text) == "string" then
    local ok, decoded = pcall(host.json_decode, text:gsub("^\239\187\191", ""))
    if ok and type(decoded) == "table" then layer = decoded end
  end

  -- 密钥只报"有没有"和提示：真值进浏览器就等于躺在任何一个开发者工具里。
  --
  -- 以前是**按路径逐个抹**的白名单（`SECRETS = {"api_key", "search.apiKey", …}`）：
  -- 白名单永远补不完 —— 实测 `providers.deepseek.api_key`、`providers.deepseek.token`
  -- 和 `proxy = "http://user:pass@proxy:8080"` 里的 `user:pass@` 依然原样带出
  -- （`providers.<id>.*` 的 id 是用户自己起的，路径根本列不完）。所以改成
  -- **按名字递归**：不看它在第几层，键名像密钥就把字符串值抹掉。
  local has = {}

  -- 提示按**字符**切，不按字节：密钥里可以有中文/日文，`sub(1, 3)` 会把一个字
  -- 劈成两半 → 非法 UTF-8 → `host.json_encode` 直接抛（实测整个 --serve 进程
  -- 退出，栈顶就是这一行）。`utf8.len` 解不开的值（外面写坏的字节）不切，
  -- 只说"已设置"。
  local function hint_of(value)
    local chars = utf8.len(value)
    if chars and chars > 8 then
      local head_end = utf8.offset(value, 4) - 1
      local tail_start = utf8.offset(value, chars - 3)
      if head_end and tail_start then
        return value:sub(1, head_end) .. "…" .. value:sub(tail_start)
      end
    end
    return "已设置"
  end

  -- 键名像密钥吗。判的是**键名**而不是值的样子（`model = "sk-…"` 那种值是用户
  -- 自己写的模型名，不该被抹）。
  --
  -- `token` / `key` 要按**整段**比：`max_output_tokens`、`compact_keep_tokens`
  -- 名字里都有 tokens，它们是数字，抹掉就变成"设置页少了一栏"。
  local function looks_secret(name)
    if type(name) ~= "string" then return false end
    local lower = name:lower()
    if lower:find("api_key", 1, true) or lower:find("apikey", 1, true) then return true end
    if lower:find("secret", 1, true) or lower:find("password", 1, true)
      or lower:find("passwd", 1, true) then return true end
    -- `estimate_ascii_per_token` 名字里带 token，可它是个比例（几个 ASCII 字符算
    -- 1 token），不是凭据 —— 抹了界面上那一栏就没法编辑了。
    if lower:match("_per_token$") then return false end
    return lower == "key" or lower:match("_key$") ~= nil
      or lower == "token" or lower:match("_token$") ~= nil
  end

  -- 代理地址里的 userinfo（`http://user:pass@proxy:8080` 的 `user:pass@`）是真能用
  -- 的凭据 —— 任何能 GET /api/settings 的本机进程、任何打开这个页面的人都能拿到。
  -- 只抹 userinfo，scheme 和 host:port 留着：设置页还看得出配了哪个代理，字段名
  -- 也不动（`proxy` 还是 `proxy`）。
  local function mask_userinfo(value, allow_schemeless)
    local scheme, rest = value:match("^([%a][%w%+%-%.]*://)(.*)$")
    if not scheme then
      -- `proxy` 也可以写成 `user:pass@proxy:8080`（不带 scheme）；别的键不这么猜。
      if not allow_schemeless then return value end
      scheme, rest = "", value
    end
    -- 取**最后一个** `@`：`user:p@ss@host` 这种带 @ 的口令也能整段抹掉。
    local at = rest:match("^.*()@")
    if not at then return value end
    local userinfo = rest:sub(1, at - 1)
    -- `@` 前面有 `/` 说明这个 @ 在路径里（`http://host/a@b`），不是凭据。
    if userinfo == "" or userinfo:find("/", 1, true) then return value end
    return scheme .. "***@" .. rest:sub(at + 1)
  end

  -- **按名字递归**。同时把 `has[路径]` 记上（提示用，路径用 `.` 拼，和原来的
  -- SECRETS 写法一致 —— 下面的 has_api_key / search_key_hint 判据仍然是
  -- `has["api_key"]` 与 `has["search.apiKey"]`）。
  local function scrub(node, prefix)
    if type(node) ~= "table" then return end
    -- 先把键名抄一份：遍历时删键（赋 nil）虽然 Lua 允许，但显式抄一遍更好读。
    local keys = {}
    for key in pairs(node) do keys[#keys + 1] = key end
    for _, key in ipairs(keys) do
      local value = node[key]
      local path = prefix == "" and tostring(key) or (prefix .. "." .. tostring(key))
      if type(value) == "table" then
        scrub(value, path)
      elseif type(value) == "string" and value ~= "" and looks_secret(key) then
        has[path] = hint_of(value)
        -- 抹成"这个键不存在"而不是写 JSON null：宿主没有 `host.json_null`
        -- （它是 nil，赋值等于删键），而 null 解码回 Lua 是个 userdata，会让后面
        -- 所有 `type(v) == "string"` 的判空悄悄失效（ui/src/components/Settings.tsx
        -- 里那段注释讲的就是这件事）。
        node[key] = nil
      elseif type(value) == "string" and value ~= "" then
        -- userinfo 不管藏在哪个键里都是能用的凭据：`proxy` 最常见，但
        -- `base_url = "https://user:pass@api.example.com/v1"` 一样会原样带出去。
        local masked = mask_userinfo(value, tostring(key):lower():find("proxy", 1, true) ~= nil)
        if masked ~= value then node[key] = masked end
      end
    end
  end
  scrub(layer, "")

  local has_key = has["api_key"] ~= nil

  -- 界面「存 key」写的是 credentials.json（`apply_settings` 的 `patch.credential` 分支），
  -- 那只进独立密钥表、不进 settings.json。上面 has[] 只扫了 settings.json 文件那一层，
  -- 于是按推荐做法存 key 之后设置页永远显示"还没设置"。这里把凭据表并进来：
  -- 只要 credentials 里有任意一家的 key，或当前路由解析得出的 key 来自 credentials，
  -- 就算已设置（提示里只说"已配置"，不把凭据值传出去）。
  local key_from_credentials = false
  if type(store.credentials) == "function" then
    local okc, creds = pcall(store.credentials)
    if okc and type(creds) == "table" then
      for _, value in pairs(creds) do
        if type(value) == "string" and value ~= "" then key_from_credentials = true break end
      end
    end
  end
  if not has_key and key_from_credentials then
    has_key = true
  end

  -- 还有第三个来源：环境变量（`NGU_API_KEY` / `OPENAI_API_KEY`，以及选了某家之后
  -- 那个厂商自己的 `NGU_<ID>_API_KEY` / `env_keys`）。`routes` 与 `doctor` 都认它 ——
  -- 以前这里的判据只有"文件里有"和"凭据表里有"，于是同一时刻设置页说"还没设置"、
  -- routes 说"key=有（env:…）"，看的人分不出哪边算数。判据统一成"这一轮到底有没有
  -- key"，只报有没有、不报值（环境变量的值同样不该进浏览器）。
  if not has_key and type(host.env) == "function" then
    local names = { "NGU_API_KEY", "OPENAI_API_KEY" }
    local provider_name = type(layer.route) == "table" and layer.route.provider or ""
    if type(provider_name) == "string" and provider_name ~= "" then
      names[#names + 1] = "NGU_" .. provider_name:upper():gsub("[^%w]", "_") .. "_API_KEY"
      local identity = package.loaded["llm.providers"]
        or (pcall(require, "llm.providers") and package.loaded["llm.providers"]) or nil
      if type(identity) == "table" and type(identity.get) == "function" then
        local okd, row = pcall(identity.get, provider_name)
        if okd and type(row) == "table" and type(row.env_keys) == "table" then
          for _, one in ipairs(row.env_keys) do names[#names + 1] = one end
        end
      end
    end
    for _, name in ipairs(names) do
      local value = host.env(name)
      if type(value) == "string" and value ~= "" then has_key = true break end
    end
  end

  -- 默认值要单独一个变量：下面那段会把 `options` 这个名字再定义一次，用来装
  -- "模型候选"数组 —— 以前两处同名，`local seen, options = {}, {}` 把上一行的
  -- `store.defaults()` 整份盖掉，于是发出去的 `defaults` 永远是那张候选数组
  -- （空的时候 encode 成 `{}`，前端 `at(defaults, path)` 一条都查不到 → 默认值
  -- 一栏全空）。名字分开是唯一可靠的修法，别再共用。
  local defaults = {}
  if type(store.defaults) == "function" then
    local ok, got = pcall(store.defaults)
    if ok and type(got) == "table" then defaults = got end
  end

  -- 模型候选来自"最近用过的"，不是写死的四个：写死的名单里没有用户真正在用的那家，
  -- 等于逼他自己去查字符串。从最近 20 个会话里扫 model 字段，几百毫秒。
  local seen, options = {}, {}
  local function note(model)
    if type(model) == "string" and model ~= "" and not seen[model] then
      seen[model] = true
      options[#options + 1] = model
    end
  end
  note(type(layer.model) == "string" and layer.model or "")
  -- host.fs.list 回的是条目表（{name=..., dir=...}），不是名字数组。
  local entries = host.fs.list(host.home .. "/sessions") or {}
  local names = {}
  for _, entry in ipairs(entries) do
    local name = type(entry) == "string" and entry or (type(entry) == "table" and entry.name) or nil
    if type(name) == "string" then names[#names + 1] = name end
  end
  table.sort(names)
  local looked = 0
  for i = #names, 1, -1 do
    if looked >= 20 then break end
    local name = names[i]
    if type(name) == "string" and name:match("%.jsonl$") then
      looked = looked + 1
      local body = host.fs.read(host.home .. "/sessions/" .. name)
      if type(body) == "string" then
        for model in body:gmatch('"model"%s*:%s*"([^"]+)"') do
          note(model)
          if #options >= 12 then break end
        end
      end
    end
  end

  -- /models 拉回来的清单也进候选（`ngu routes --refresh` 写进 models.json）。
  do
    local catalog = package.loaded["llm.catalog"] or (pcall(require, "llm.catalog") and package.loaded["llm.catalog"]) or nil
    local base = type(layer.base_url) == "string" and layer.base_url or ""
    local provider = type(layer.route) == "table" and layer.route.provider or ""
    local identity = package.loaded["llm.providers"]
    if base == "" and type(identity) == "table" and type(provider) == "string" and provider ~= "" then
      local ok, row = pcall(identity.get, provider)
      if ok and type(row) == "table" then base = row.base_url end
    end
    if type(catalog) == "table" and base ~= "" and type(catalog.list) == "function" then
      local got = catalog.list(host.home, base)
      for _, item in ipairs(type(got) == "table" and got or {}) do note(item.id) end
    end
  end

  local out = {
    layer = layer,
    -- 数组字段用 as_array：空的时候得编成 `[]`，不是 `{}`（前端按数组读）。
    model_options = as_array(options),
    defaults = defaults,
    file = store.path(),
    last_pack = M.last_pack,
    has_api_key = has_key,
    -- 凭据表里存的那份没有 hint 可报（我们确实不读它的值来拼提示）；只说"已配置"。
    -- 提示（掩码）：文件里的那把 → 按字符打的掩码；只来自凭据表/环境变量的那把
    -- 没有掩码可给（我们确实不读那种来源的值来拼提示），只说"已配置"。
    api_key_hint = has["api_key"] or (has_key and "已配置" or ""),
    has_search_key = has["search.apiKey"] ~= nil or has["search.api_key"] ~= nil,
    search_key_hint = has["search.apiKey"] or has["search.api_key"] or "",
    last_apply = M.last_apply,
    -- 盘上那份设置读不出来的原因（`settings_for` 记的，见文件开头）。空串 = 这一轮
    -- 读到了。文件坏了的时候**进程还在跑**，靠这个字段让界面说得出来是哪坏了 ——
    -- 否则设置页只是一片默认值，"我的配置怎么全没了"。
    settings_error = M.settings_error or "",
  }

  -- 设置页要的三样：当前路由、可选模型（/models 缓存）、各家供应商（key 只报有没有）。
  do
    local okr, route = pcall(store.route, nil)
    if okr and type(route) == "table" then
      out.route_now = { provider = route.provider, model = route.model, api = route.api,
        base_url = route.base_url, key_from = route.key_from }
    end
    local catalog = package.loaded["llm.catalog"]
      or (pcall(require, "llm.catalog") and package.loaded["llm.catalog"]) or nil
    local identity = package.loaded["llm.providers"]
      or (pcall(require, "llm.providers") and package.loaded["llm.providers"]) or nil
    if type(catalog) == "table" and type(catalog.list) == "function" then
      local base = out.route_now and out.route_now.base_url or ""
      local items = base ~= "" and catalog.list(host.home, base) or {}
      -- 清单空而有 key：每个进程试一次（拉不到就等界面上的刷新按钮），别让下拉一直空着。
      if #items == 0 and base ~= "" and type(out.route_now) == "table"
        and out.route_now.key_from ~= nil and not M._catalog_tried then
        M._catalog_tried = true
        pcall(catalog.refresh, host.home, { base_url = base,
          api = out.route_now.api, key = okr and type(route) == "table" and route.key or nil,
          proxy = store.read("proxy"), timeout = 6 })
        items = catalog.list(host.home, base)
      end
      local list = {}
      for _, item in ipairs(items) do
        list[#list + 1] = { id = item.id, name = item.name,
          context = item.context, endpoints = item.endpoints }
      end
      out.model_catalog = as_array(list)
    end
    do
      local creds = type(store.credentials) == "function" and store.credentials() or {}
      local env = type(host.env) == "function" and host.env or function() return nil end
      local rows, seen = {}, {}
      local active = type(out.route_now) == "table" and out.route_now.provider or ""
      local config_providers = type(layer.providers) == "table" and layer.providers or {}
      local function has_key_of(id, decl)
        if type(creds[id]) == "string" and creds[id] ~= "" then return true end
        local names = {}
        if type(decl) == "table" and type(decl.env_keys) == "table" then
          for _, one in ipairs(decl.env_keys) do names[#names + 1] = one end
        end
        if type(id) == "string" then
          names[#names + 1] = "NGU_" .. id:upper():gsub("[^%w]", "_") .. "_API_KEY"
        end
        for _, one in ipairs(names) do
          local value = type(env) == "function" and env(one) or nil
          if type(value) == "string" and value ~= "" then return true end
        end
        return false
      end
      -- legacy：平铺 base_url / api_key / model 的那套（老配置就是它）
      --
      -- `has_key` 必须是 legacy **自己**能不能拿到 key，而不是前面那个"任意一家的
      -- 凭据表非空"的 has_key：实测 credentials 里只有 deepseek 的 key 时，这一行
      -- 会报 has_key=true，而 routes 同时说"key=无" —— 界面给一个根本打不通的
      -- 配置打上"有 key"的绿勾。legacy 的 key 只有三个来源：平铺 api_key、
      -- credentials.legacy、环境变量 NGU_API_KEY / OPENAI_API_KEY。
      local legacy_has_key = has["api_key"] ~= nil
        or (type(creds["legacy"]) == "string" and creds["legacy"] ~= "")
      if not legacy_has_key and type(env) == "function" then
        for _, name in ipairs({ "NGU_API_KEY", "OPENAI_API_KEY" }) do
          local value = env(name)
          if type(value) == "string" and value ~= "" then legacy_has_key = true break end
        end
      end
      rows[#rows + 1] = {
        id = "legacy", name = "legacy（平铺配置）",
        api = type(out.route_now) == "table" and out.route_now.api or "openai-completions",
        base_url = (type(out.route_now) == "table" and out.route_now.base_url)
          or (type(layer.base_url) == "string" and layer.base_url) or "",
        has_key = legacy_has_key, active = active == "legacy" or active == "",
        legacy = true,
      }
      seen["legacy"] = true
      if type(identity) == "table" and type(identity.list) == "function" then
        for _, id in ipairs(identity.list()) do
          local okp, row = pcall(identity.get, id)
          if okp and type(row) == "table" then
            local override = type(config_providers[id]) == "table" and config_providers[id] or nil
            rows[#rows + 1] = {
              id = id, name = row.name,
              api = (override and type(override.api) == "string" and override.api ~= "" and override.api) or row.api,
              base_url = (override and type(override.base_url) == "string" and override.base_url ~= "" and override.base_url)
                or row.base_url,
              has_key = has_key_of(id, row), active = active == id,
              models = #(row.models or {}),
            }
            seen[id] = true
          end
        end
      end
      -- 用户自己加的（settings.json 里 providers 有、内置表没有的）
      for id, entry in pairs(config_providers) do
        if type(id) == "string" and id ~= "" and not seen[id] and type(entry) == "table" then
          rows[#rows + 1] = {
            id = id, name = type(entry.name) == "string" and entry.name or id,
            api = type(entry.api) == "string" and entry.api or "openai-completions",
            base_url = type(entry.base_url) == "string" and entry.base_url or "",
            has_key = has_key_of(id, entry), active = active == id, custom = true,
          }
          seen[id] = true
        end
      end
      out.providers = as_array(rows)
    end
  end
  if type(host.publish_settings) == "function" then
    -- 编码失败不能把进程带走（见本函数开头的 encode_out）：退一份**形状完全一样、
    -- 但每个字段都是空值**的快照，并在 error 字段里说清是哪一次编码失败了。
    -- 界面那边读不到 defaults 就是"默认值一栏空着"，比服务死掉好太多。
    local text, encode_err = encode_out(out)
    if text == nil then
      io.stderr:write(("[serve] 设置快照编不出来：%s\n"):format(tostring(encode_err)))
      text = encode_out({
        layer = {}, model_options = EMPTY_ARRAY, model_catalog = EMPTY_ARRAY,
        defaults = EMPTY_ARRAY, providers = EMPTY_ARRAY, file = store.path(),
        has_api_key = has_key, has_search_key = out.has_search_key,
        publish_error = tostring(encode_err),
        settings_error = M.settings_error or "",
      }) or "{}"
    end
    host.publish_settings(text)
  end
end
--- 把"装了哪些包、哪些停着"推给界面（设置页那一栏读它）。
function M.publish_installed()
  local ledger = package.loaded["pack.ledger"]
  local scope = package.loaded["pack.scope"]
  if type(ledger) ~= "table" or type(scope) ~= "table" then return end

  local ok, entries = pcall(ledger.entries, {})
  if not ok or type(entries) ~= "table" then return end

  local out = {}
  for name, entry in pairs(entries) do
    local dir = type(entry) == "table" and entry.dir or nil
    local off = false
    if type(dir) == "string" and type(scope.disabled) == "function" then
      local called, flag = pcall(scope.disabled, name, dir, nil)
      off = called and flag == true
    end
    out[#out + 1] = {
      name = name,
      version = type(entry) == "table" and entry.version or nil,
      scope = type(entry) == "table" and entry.scope or nil,
      enabled = not off,
    }
  end
  table.sort(out, function(a, b) return tostring(a.name) < tostring(b.name) end)

  if type(host.publish_installed) == "function" then
    -- 空表会被编码成 {} 而不是 []（和 /api/packs 同一个坑）。
    --
    -- 编码要包 pcall：包名/版本号来自用户磁盘上的目录名，里面可以有非法 UTF-8
    -- 的字节，而 `host.json_encode` 遇到它是**抛错**，会把推清单这条循环带崩。
    -- 编不出来就退一份空数组：界面显示"没有装包"，比服务死掉好。
    local ok_enc, text = pcall(host.json_encode, out)
    if not ok_enc or type(text) ~= "string" then
      io.stderr:write("[serve] 已装包清单编不出来："
        .. (tostring(text):match("^(.-)\n") or tostring(text)) .. "\n")
      text = "[]"
    end
    host.publish_installed(#out == 0 and "[]" or text)
  end
end

--- 把一个包开起来或停掉。返回是否成功、以及失败原因。
function M.apply_pack_toggle(text)
  local ledger = package.loaded["pack.ledger"]
  local scope = package.loaded["pack.scope"]
  if type(ledger) ~= "table" or type(scope) ~= "table" then
    return false, "没有 pack.ledger / pack.scope"
  end
  local ok, patch = pcall(host.json_decode, text)
  if not ok or type(patch) ~= "table" then return false, "不是 JSON 对象" end
  local name = patch.name
  if type(name) ~= "string" or name == "" then return false, "缺 name" end

  -- 目录**不再是前提**：账本里的目录常常和磁盘对不上（账本 browser-use-1.1.0，
  -- 磁盘 1.0.0）。停用按包名记名单，目录有就顺手维护标记，没有也照样停得掉。
  local called, entries = pcall(ledger.entries, {})
  local entry = called and type(entries) == "table" and entries[name] or nil
  local dir = type(entry) == "table" and entry.dir or nil

  -- 用**停用名单**（按包名），不是往包目录里写标记：服务器上账本的目录常常和磁盘
  -- 对不上，写标记会写进不存在的路径 —— 那就是"包停不掉"的真正原因。
  local done, why
  if patch.enabled == true then
    done, why = scope.enable(name)
  else
    done, why = scope.disable(name)
  end
  if not done then
    M.last_pack = { name = name, enabled = patch.enabled == true, ok = false, error = tostring(why) }
    return false, tostring(why)
  end
  -- 目录标记顺手也维护一下（两个方向都做，读的时候任一为真即视为停用）。
  if type(dir) == "string" then
    local marker = dir .. "/" .. (scope.MARKER or ".ngu-disabled")
    if patch.enabled == true then
      if host.fs.exists(marker) then pcall(host.fs.remove, marker) end
    elseif host.fs.exists(dir) then
      pcall(host.fs.write, marker, "")
    end
  end
  M.last_pack = { name = name, enabled = patch.enabled == true, ok = true }

  -- 启停改变了"哪些包该装载"：代际号必须跟着涨，否则正在跑的回合（下一次请求前
  -- 会查代际号重建工具表/提示词）看不到这次变更，模型手里还是旧工具。
  local pack_load = package.loaded["pack.load"]
  if type(pack_load) == "table" and type(pack_load.bump) == "function" then
    pcall(pack_load.bump)
  end

  -- 启停会改变"哪些包的界面该上"，两份快照都要重推；设置快照也带上这次的结果，
  -- 否则界面上"停用失败"永远没有下文。
  M.publish_installed()
  M.publish_packs()
  M.publish_settings()
  return true
end

--- 取一次界面提交的启停改动。
function M.drain_packs(wait_ms)
  if type(host.next_pack_toggle) ~= "function" then return false end
  local text = host.next_pack_toggle(wait_ms or 0)
  if type(text) ~= "string" then return false end
  -- 同 drain_settings：主循环每 0.5 秒调一次，不能让它把服务带走（apply_pack_toggle
  -- 里要读账本、写标记、推两份快照 —— 每一处都会抛）。
  local called, ok, why = pcall(M.apply_pack_toggle, text)
  if not called then
    report_once("[serve] 切包出错（服务继续跑）", ok)
    return true
  end
  if not ok and type(host.log) == "function" then
    host.log { level = "warn", text = "切包失败：" .. tostring(why) }
  end
  return true
end

--- 把界面提交的改动写进去。返回改了几个键。
---
--- 只写白名单里的键；写完重新加载一次，让内存里的合并结果立刻跟上 —— 否则
--- 界面显示"已保存"，下一轮请求用的还是旧值。
--- 允许界面改的顶层键。
---
--- 白名单而不是"来什么写什么"：一次保存就能顺手写进一个不认识的键，
--- 而 settings 读的时候就多一层没人预期的覆盖。
local EDITABLE = {
  model = true, base_url = true, api_key = true, proxy = true,
  reasoning_effort = true, delivery = true, api = true,
  image_auto_compress = true, image_compress_over_kb = true,
  image_max_side = true, image_jpeg_quality = true,
  context_window = true, max_output_tokens = true, fallback_context_window = true,
  compact_percent = true, compact_keep_recent = true, compact_keep_tokens = true,
  compact_chunk_tokens = true, compact_min_summarize = true, compact_max_facts = true,
  estimate_ascii_per_token = true, estimate_per_message = true,
  max_steps = true, tool_timeout_secs = true, tool_output = true,
  subagent_max_depth = true, subagent_wall_secs = true,
  delegate_cli = true,
  mcp_timeout_secs = true, plugin_timeout_secs = true, job_wait_secs = true,
  download_timeout_secs = true, pack_copy_timeout_secs = true,
  stream_idle_secs = true, llm_retry_times = true, network = true, search = true,
  session_list_count = true, session_open_radius = true,
  -- 提供方目录与路由：形状是表，界面要能整块写
  providers = true, route = true,
}

--- 会话级覆盖允许写的键。
---
--- 一个对话能改的是"它自己怎么跑"：走哪家 API、用哪个模型、上下文多大。
--- 全局的默认值它不该能改 —— 那会变成一个对话偷偷改了所有人的配置。
local SESSION_EDITABLE = {
  route = true, model = true, base_url = true, proxy = true,
  reasoning_effort = true, context_window = true, max_output_tokens = true,
  delivery = true, packs = true,
}

--- 把一次改动写进某个会话自己的设置文件。返回写入条数、失败原因。
function M.apply_session_settings(session, patch)
  if type(session) ~= "string" or session == "" then return 0, "缺会话 id" end
  -- id 要拼进路径：不拦分隔符和 `..`，这里就成了"在任意目录里写 settings.json"
  -- （可写 base_url / proxy / packs）。session.lua 的 path_of 早就这么拦了，
  -- 这个入口漏了 —— 审计实测 `../escape-probe` 真写出来了。
  if session:find("[/\\]") or session:find("%.%.") then
    return 0, ("会话 id 里有路径成分：%q"):format(session)
  end
  local dir = (host.home or ".") .. "/sessions/" .. session
  local made, mkdir_err = host.fs.mkdirp(dir)
  if not made then return 0, ("建不了 %s：%s"):format(dir, tostring(mkdir_err)) end

  local path = dir .. "/settings.json"
  local current = {}
  local text = host.fs.read(path)
  if type(text) == "string" then
    local ok, decoded = pcall(host.json_decode, text:gsub("^\239\187\191", ""))
    if ok and type(decoded) == "table" then current = decoded end
  end

  local wrote, failed = 0, {}
  for key, value in pairs(patch) do
    local top = tostring(key):match("^([%w_%-]+)")
    if not SESSION_EDITABLE[top] then
      failed[#failed + 1] = ("%s: 不能只对这一个对话生效"):format(tostring(key))
    else
      current[key] = value
      wrote = wrote + 1
    end
  end
  local ok, encoded = pcall(host.json_encode, current)
  if not ok then return 0, "编码失败" end
  local saved, save_err = host.fs.write(path, encoded)
  if not saved then return 0, ("写不了 %s：%s"):format(path, tostring(save_err)) end
  M.last_apply = { wrote = wrote, error = #failed > 0 and table.concat(failed, "; ") or nil, scope = session }
  return wrote, #failed > 0 and table.concat(failed, "; ") or nil
end

function M.apply_settings(text)
  local store = package.loaded["settings"]
  if type(store) ~= "table" or type(store.write) ~= "function" then return 0, "没有 settings 模块" end
  local ok, patch = pcall(host.json_decode, text)
  if not ok or type(patch) ~= "table" then return 0, "设置不是 JSON 对象" end

  -- 界面可以指定"这次改的是哪个作用域"：不带就是全局。
  -- 带 session 时只写这个对话自己的覆盖文件（sessions/<id>/settings.json）。
  local scope_session = type(patch.scope) == "table" and patch.scope.session or nil
  local scope_kind = type(patch.scope) == "table" and patch.scope.kind or "global"
  if scope_kind == "session" then
    local fields = patch.patch
    if type(fields) ~= "table" then return 0, "缺 patch" end
    return M.apply_session_settings(scope_session, fields)
  end
  patch.scope = nil
  patch.patch = nil

  -- 界面上的「刷新模型清单」按钮：它是动作不是设置键，不进 settings.json。
  local refresh_models = patch.refresh_models == true
  patch.refresh_models = nil
  local refresh_note = nil
  if refresh_models then
    local catalog = package.loaded["llm.catalog"]
      or (pcall(require, "llm.catalog") and package.loaded["llm.catalog"]) or nil
    local okr, route = pcall(store.route, nil)
    if type(catalog) ~= "table" or not okr or type(route) ~= "table"
      or (route.base_url or "") == "" then
      refresh_note = "没有可拉清单的 base_url（先设 base_url / route）"
    else
      local items, err = catalog.refresh(host.home, {
        base_url = route.base_url, api = route.api, key = route.key,
        proxy = store.read("proxy"), timeout = 15,
      })
      if type(items) == "table" then
        M._catalog_tried = true
        refresh_note = ("已拉到 %d 个模型"):format(#items)
      else
        refresh_note = ("拉清单失败：%s"):format(tostring(err))
      end
    end
  end

  -- 界面上「存 key」：密钥表是独立的 credentials.json，不进 settings.json。
  local credential = patch.credential
  patch.credential = nil
  local credential_note = nil
  if type(credential) == "table" and type(credential.provider) == "string" and credential.provider ~= "" then
    local key_value = type(credential.key) == "string" and credential.key or ""
    if key_value == "" then
      credential_note = "key 是空的，什么都没存"
    elseif type(store.set_credential) ~= "function" then
      credential_note = "这个内核没有 set_credential"
    else
      local saved, set_err = store.set_credential(credential.provider, key_value)
      credential_note = saved and ("已保存 " .. credential.provider .. " 的 key") or ("存不了：" .. tostring(set_err))
    end
  end

  -- 先读盘。没有这一步，`settings.write` 拿到的是空表，一次保存就能把整份
  -- 设置压成一条（实测真的发生了）。
  --
  -- **必须 pcall**：`settings.load` 对坏文件是 error 而不是返回 nil, err（文件
  -- 存在但解析不了是错误 —— 调用方紧接着要写，拿默认值去写会毁掉它能救回来的
  -- 内容）。而这个函数是 `drain_settings` 在 `--serve` 主循环里每 0.5 秒调一次
  -- 的：裸调的话，一份坏 settings.json + 界面上任何一次保存 = 服务整个退掉。
  local loaded_call, loaded, load_err = pcall(store.load, host.home)
  if not loaded_call then
    local why = tostring(loaded):gsub("^.-:%d+: ", ""):gsub("%s+$", "")
    M.settings_error = why
    return 0, ("读不了现有设置，为了不覆盖它，这次一个字都没写：%s"):format(why)
  end
  if not loaded then
    return 0, ("读不了现有设置，为了不覆盖它，这次一个字都没写：%s"):format(tostring(load_err))
  end
  M.settings_error = nil

  local wrote, failed = 0, {}
  for key, value in pairs(patch) do
    local top = tostring(key):match("^([%w_]+)")
    if not EDITABLE[top] then
      failed[#failed + 1] = ("%s: 不在可改范围内"):format(tostring(key))
    elseif type(key) ~= "string" or key:find("[^%w_%.]") then
      failed[#failed + 1] = ("%s: 键名不合法"):format(tostring(key))
    else
      -- 数值 vs 字符串看**默认值**的类型：界面把 "75" 传上来，原样写进文件会让
      -- 压缩那一侧读到 string，而那种错只在真正压缩时才炸。
      local expected
      if type(store.defaults) == "function" then
        local okd, defaults = pcall(store.defaults)
        if okd and type(defaults) == "table" then
          local node = defaults
          for part in tostring(key):gmatch("[^%.]+") do
            node = type(node) == "table" and node[part] or nil
          end
          expected = type(node)
        end
      end
      -- `NUMERIC` 里的键**一定**是数字（哪怕 DEFAULTS 里没有它 —— `max_output_tokens`
      -- 就是故意的"不设默认"，于是只看 `expected == "number"` 会漏掉它：实测
      -- POST {"max_output_tokens": 0} 被写进去了，而内核那边 0 = 不发这一项）。
      if (expected == "number" or NUMERIC[key] ~= nil) and value ~= false then
        local number = tonumber(value)
        if not number then
          failed[#failed + 1] = ("%s: 需要数字，收到 %s"):format(key, tostring(value))
          value = nil
        else
          -- 范围校验（NUMERIC）：`estimate_ascii_per_token = 0` 会让估算算出 inf，
          -- 而那时候界面已经回了一句"已保存"。这里拒掉、原值不动。
          local fit, why_not = numeric_ok(key, number)
          if not fit then
            failed[#failed + 1] = why_not
            value = nil
          else
            value = number
          end
        end
      end
      if value ~= nil then
        local written, why = store.write(key, value)
        if written then wrote = wrote + 1
        else failed[#failed + 1] = ("%s: %s"):format(key, tostring(why)) end
      end
    end
  end
  -- 写完之后重读一次，让内存里的合并结果跟上（写了几个键就有几个键变了）。
  pcall(store.load, host.home)
  local why = #failed > 0 and table.concat(failed, "; ") or nil
  -- 记一笔给界面看：一次保存里哪些键被拒，页面上要说得出来，否则"点了保存什么
  -- 都没变"这种事只能靠猜。
  M.last_apply = { wrote = wrote, error = why, at = os.time(), models = refresh_note, credential = credential_note }
  if why then return wrote, why end
  return wrote
end
--- 取一次界面提交的改动并应用（没给超时就非阻塞）。
function M.drain_settings(wait_ms)
  if type(host.next_settings) ~= "function" then return false end
  local text = host.next_settings(wait_ms or 0)
  if type(text) ~= "string" then return false end
  -- **必须 pcall**：这个函数是 `--serve` 主循环每 0.5 秒调一次的，一抛整进程退。
  -- 一份坏 settings.json、一条带非法 UTF-8 的键值都能让 apply_settings/publish 抛
  -- （实测过：密钥里带中文 → json_encode 抛 → 服务没了）。排进来的这条改动没写成
  -- 就是没写成，回一句 stderr 就好，服务得活着等下一次。
  local applied, wrote_or_err, why = pcall(M.apply_settings, text)
  if not applied then
    report_once("[serve] 应用设置出错（服务继续跑）", wrote_or_err)
  elseif type(why) == "string" and why ~= "" then
    -- 有键被拒：`apply_settings` 自己已经把细节写进 `M.last_apply`（含 models /
    -- credential 两条附注），界面读得到 —— 这里**不要**用一份简版盖掉它。
    -- stderr 也要有一行（界面可能没有人在看），同一句只打一次。
    report_once("[serve] 这次保存有键被拒", why)
  end
  -- 快照同步也要兜：里面还有 json_encode（非法 UTF-8 会抛）。
  local pushed, push_err = pcall(M.publish_settings)
  if not pushed then
    report_once("[serve] 推设置快照出错（服务继续跑）", push_err)
  end
  return true
end

--- 把当前会话列表推给 HTTP 线程。
---
--- 推送而不是查询：`/api/sessions` 由 HTTP 线程回答，而它碰不到 Lua。
--- 哪些包带界面，推给 HTTP 线程。
---
--- # 约定（不需要清单文件）
---
--- 一个包的 `ui/` 目录里最多三种东西，名字固定：
---   * `theme.css`  —— 主题与外观。加载即生效，能整块换掉配色和间距
---   * `slot.js`    —— ES 模块，拿 `window.ngu` 往具名插槽里挂东西
---   * `panel.html` —— 右栏面板，跑在 iframe 里（包和壳互不污染）
---
--- 用约定而不是清单字段：清单多一个字段，作者就多一处可能写错的地方，而
--- "目录里有没有这个文件"是零成本的真相。
function M.publish_packs()
  local packs = {}
  local ledger = need("pack.ledger")
  if type(ledger) == "table" and type(ledger.entries) == "function" then
    local ok, entries = pcall(ledger.entries, {})
    if ok and type(entries) == "table" then
      for name, entry in pairs(entries) do
        local dir = type(entry) == "table" and entry.dir or nil
        if type(dir) == "string" and dir ~= "" then
          local ui = dir .. "/ui"
          -- `pcall` 返回两个值：成功与否、以及函数的结果。只接第一个的话
          -- `off` 就是"调用有没有成功"，于是"停用"这个判断永远为假 ——
          -- 实测表现是清单永远是空的，而且没有任何地方报错。
          local called, off = pcall(ledger.disabled, name, {})
          if host.fs.exists(ui) and not (called and off) then
            -- 目录名是 `<名字>-<版本>`，不是包名。界面文件按目录取，
            -- 所以清单里要把这个目录名带出去，页面才知道往哪要文件。
            local one = {
              id = name,
              version = entry.version,
              dir = dir:match("([^/]+)$"),
            }
            if host.fs.exists(ui .. "/theme.css") then one.css = true end
            if host.fs.exists(ui .. "/slot.js") then one.js = true end
            if host.fs.exists(ui .. "/panel.html") then one.panel = true end
            if one.css or one.js or one.panel then packs[#packs + 1] = one end
          end
        end
      end
    end
  end
  -- 名字排序：pairs 的顺序不保证，而这份清单会进页面，两次运行该给同样的顺序。
  table.sort(packs, function(a, b) return a.id < b.id end)
  if type(host.publish_packs) == "function" then
    -- 空表会被编码成 `{}` 而不是 `[]`（Lua 的空表既可能是字典也可能是数组），
    -- 而页面那边按数组读 —— 收到 `{}` 就是"一个包都没有"，永远装不上任何界面。
    -- 编码包 pcall：`id` / `dir` 来自磁盘上的目录名（可以是非法 UTF-8），而
    -- json_encode 遇到那种串是抛错 —— 一抛就把推清单这条路带崩。
    local ok_enc, text = pcall(host.json_encode, packs)
    if not ok_enc or type(text) ~= "string" then
      io.stderr:write("[serve] 包清单编不出来："
        .. (tostring(text):match("^(.-)\n") or tostring(text)) .. "\n")
      text = "[]"
    end
    host.publish_packs(#packs == 0 and "[]" or text)
  end
  return packs
end

function M.publish()
  local ok, list = pcall(function()
    local rows = need("session").list()
    -- 钉住了会话的进程（`--serve :port --session <id>`）只报它自己那一个。
    --
    -- 不这么做的话：手机上打开某个对话的独立端口，侧栏里还是全部 269 个会话，
    -- 点任何一个都在这个进程里加载 —— 那"一个对话一个进程"就只剩口号了。
    -- 只有**工作进程**（入口为某个对话自动起的那份）才只报它自己那一条。
    --
    -- 原来这里按 pinned_session 判断，结果窗口模式也被过滤成一条：侧栏只剩一个
    -- 对话，切都没法切（用户说的"连对话都切不了"）。窗口是给人用的，要看全部。
    local worker = type(host.env) == "function" and host.env("NGU_WORKER") or nil
    if worker ~= nil and worker ~= "" and pinned_session ~= nil and type(rows) == "table" then
      local only = {}
      for _, row in ipairs(rows) do
        if row.id == pinned_session then only[#only + 1] = row end
      end
      return only
    end
    return rows
  end)
  if ok and type(list) == "table" then
    -- 空表必须发 `[]` 而不是 `json_encode({})` 出来的 `{}`：前端 api.ts 的 sessions()
    -- 要求数组，空 home（第一次装）拿到 `{}` 会让侧栏直接报错。同文件装包/包清单
    -- 两处早就这么写了（`#out == 0 and "[]"`），这里是唯一漏掉的一处。
    -- 编码包 pcall：会话 id 与标题来自磁盘上的文件（标题是模型/用户的原样文本，
    -- 可以含非法 UTF-8），而 json_encode 遇到那种串是抛错 —— 一抛就把推清单这条
    -- 循环带崩。编不出来退一份空数组（侧栏空着，但服务还活着）。
    local ok_enc, text = pcall(host.json_encode, list)
    if not ok_enc or type(text) ~= "string" then
      io.stderr:write("[serve] 会话清单编不出来："
        .. (tostring(text):match("^(.-)\n") or tostring(text)) .. "\n")
      text = "[]"
    end
    host.publish_sessions(#list == 0 and "[]" or text)
  else
    io.stderr:write("[serve] 读不了会话列表")
    io.stderr:write("\n")
  end
end

--- 跑掉队列里的一条 prompt。队列空着就立刻返回 false。
---
--- 窗口那个 tick 和 serve 那个死循环都叫它，所以它自己不能带状态：一轮对话
--- 跑多久，这里就阻塞多久，调用方负责别重入。
---
--- `wait_ms` 是"没活的时候在宿主里等多久"。窗口的 tick 必须给 0（它占着事件
--- 循环，多等一毫秒界面就卡一帧）；`--serve` 给一个正数，让等待落在宿主的条件
--- 变量上而不是 Lua 的空转上 —— 以前这里恒为 0，于是服务一启动就把一整颗 CPU
--- 烧在"没有活"这件事上（实测空闲 101% 单核）。
function M.handle_prompt(flags, wait_ms)
  -- 这一轮挂着的锁文件路径（写出来给侧栏看"运行中"）。
  -- （回合在不在跑）不再靠锁文件：工作进程从自己 emit 的事件里答（host/registry.rs）。
  local runner = need("cli.run")
  local get = settings_for(flags)

  -- 从队列里取一条。这一行曾经被编辑弄丢过：`raw` 变成全局 nil，于是每一轮
  -- 都 json_decode 失败直接 return false —— 回合从来不执行，而且不报错。
  local raw = host.next_prompt and host.next_prompt(wait_ms or 0) or nil
  if type(raw) ~= "string" then return false end

  local ok, body = pcall(host.json_decode, raw)
  if not (ok and type(body) == "table" and type(body.text) == "string") then
    return false
  end

  -- 一轮跑多久：子代理进程（NGU_SUBAGENT=1）受 subagent_wall_secs 限制，到点当作被停止。
  local wall_started = host.now and host.now() or os.time() * 1000
  local wall_limit = 0
  if type(host.env) == "function" and host.env("NGU_SUBAGENT") == "1" then
    wall_limit = tonumber(get("subagent_wall_secs")) or 0
  end
  local function cancelled()
    if host.cancelled() then return true end
    if wall_limit > 0 then
      local now_ms = host.now and host.now() or os.time() * 1000
      if now_ms - wall_started >= wall_limit * 1000 then return true end
    end
    return false
  end

  local run_ok, run_err = pcall(runner.run, {
    prompt = body.text,
        -- 钉住的会话优先：用 `--serve :port --session <id>` 起来的进程，
        -- 自己就代表这个对话 —— 谁发消息都算在这个会话上。
        session = body.session or pinned_session,
    settings = get,
    -- 停止按钮的读端。宿主的 `/api/cancel` 翻转一块原子内存，这里每一帧问一次；
    -- 循环在两次请求之间、两段流之间、每个工具之间都会问，所以按下去之后的下一步
    -- 就停，而不是等这一轮跑完。
    cancel = cancelled,
    deps = {
      message = need("message"),
      llm = need("llm"),
    -- 每轮按**这条消息属于的会话**建工具表：包、MCP、技能都跟着它走。
    -- 之前只在进程启动时建一次，"这个对话只用这几个包"就没有生效点
    -- （实测：会话点名 packs 后，日志里照样在装载别的包）。
    tools = tools_for(flags, body.session),
      ["session.append"] = need("session.append"),
    },
    -- 函数而不是字符串：`agent.loop` 在包集合变化时会再问一次（对话中途换包）。
    system = function() return system_for(get, flags) end,
    model = get("model"),
    -- 代际号变了就重建工具表：`tools_for` 会 reset 再重新装一遍包的工具。
    refresh = function() tools_for(flags, body.session) end,
    on_event = function(event)
      -- 终端那份由 cli.run 内部渲染，这里只推给浏览器：两处都调会让每行打两遍。
      -- 会话一开始就把清单推一次。
      --
      -- 不推的话，新对话在侧栏里迟迟不出现：handle_prompt 整轮阻塞着 serve 的循环，
      -- 那个"每 20 圈重推清单"根本排不上队（实测：会话文件第 2 秒就写出来了，
      -- 清单 8 秒后还是旧的条数）。用户"新开一个对话，几秒后切走"就找不到它了。
      -- 会话开始**和**结束都推一次清单：侧栏的标题、时间、"最近聊过"都要立刻动，
      -- 之前只在开始时推，回合结束后那个对话仍停在旧位置（用户说"刷新不及时"）。
      if type(event) == "table" then
        -- 不再挂锁文件：回合在不在跑这件事，工作进程从自己 emit 的事件里答
        -- （host/registry.rs 的 observe + /api/status），入口要用就去问那个进程。
        -- 那份 <id>.lock 有两个毛病：进程被杀就僵死、还得靠 pid 判活。
        if event.ev == "session.start" or event.ev == "session.end" or event.ev == "turn.end" then
          M.publish()
        end
      end
      -- 事件只进本进程的 bus（host.emit）—— 小前端（iframe）直连它的 /events。
      --
      -- **先编码再 pcall**：`pcall(host.emit, host.json_encode(event))` 里的
      -- json_encode 是实参，pcall 还没调它就先算完了 —— event 里带着模型/工具的
      -- 原样文本（可以是非法 UTF-8），那一抛就绕过 pcall 把 --serve 带走。
      -- safe_encode 编不出来会退一条只剩 ev 的替身：流不断，界面也知道丢了一条。
      local emit_ok, emit_err = pcall(host.emit, safe_encode(event))
      if not emit_ok then
        io.stderr:write("[serve] emit 失败: " .. tostring(emit_err))
        io.stderr:write("\n")
      end
    end,
  })
  if not run_ok then
    host.emit(safe_encode({ ev = "error", message = tostring(run_err) }))
  end



  -- 每轮之后刷新：新会话要出现在列表里，包集合也可能变了（对话中途换包）。
  M.publish()
  M.publish_packs()
  M.publish_installed()
  return true
end

--- 起 HTTP 服务，然后在这个线程上等活干。
---
--- # 为什么是这个形状
---
--- Lua 状态只能由创建它的线程碰，所以 HTTP 在宿主的另一个线程上跑，它不调
--- Lua：prompt 进队列，事件出队列，中间只过字符串。这个线程从 `host.next_prompt`
--- 拉一条，跑完，再拉下一条。对话阻塞的是这里，浏览器那边照样能轮询进度。

--- 每多久重推一次会话清单（单位：循环次数）。
local publish_tick = 0

function M.serve(flags)
  pinned_session = type(flags.session) == "string" and flags.session ~= "" and flags.session or nil
  -- 钉住的 serve 进程（工作进程自己）也告诉宿主"我就是那个对话"：
  -- 不告诉的话，它收到自己会话的请求会再起一份工作进程 —— 能无限套。
  if pinned_session ~= nil and type(host.setenv) == "function" then
    pcall(host.setenv, "NGU_PINNED", pinned_session)
  end
  -- 一上来就把它的会话文件建出来（只有 header）。
  --
  -- 以前文件要等"第一条消息"才写：壳刚点「新对话」时目录里没有它 → 列表里没有 →
  -- 刷新/切走就"对话丢失"。现在工作进程一被起就落文件，壳那边立刻能看到。
  if pinned_session ~= nil then
    -- 这个 id 来自 `--session <id>`（用户在命令行直接给的），要拼进路径：拦分隔符
    -- 和 `..`。不拦的话 `--session ../../etc` 就是"在任意目录建 sessions/<id>.jsonl"。
    -- 拦下来就当成没钉住（服务照常起，只是不在启动时建文件）。
    if pinned_session:find("[/\\]") or pinned_session:find("%.%.") then
      io.stderr:write(("[serve] 会话 id 里有路径成分，忽略：%q\n"):format(pinned_session))
      pinned_session = nil
    end
  end
  if pinned_session ~= nil then
    local path = host.home .. "/sessions/" .. pinned_session .. ".jsonl"
    if not host.fs.exists(path) then
      local store = package.loaded["settings"]
      local model = "deepseek/deepseek-v4.1-flash"
      if type(store) == "table" and type(store.read) == "function" then
        local ok, value = pcall(store.read, "model")
        if ok and type(value) == "string" and value ~= "" then model = value end
      end
      pcall(function() require("session.new").new({ id = pinned_session, model = model }) end)
      -- 建好了就通知入口（它重推清单 + emit 事件）：壳不用等下一次轮询才看见新对话。
      local entry = type(host.env) == "function" and host.env("NGU_ENTRY_URL") or nil
      if type(entry) == "string" and entry ~= "" and type(host.net) == "table"
        and type(host.net.request) == "function" then
        pcall(host.net.request, {
          url = entry .. "/api/internal/changed", method = "POST",
          headers = { { "content-type", "application/json" } },
          -- `session.new` / `session.start` 这种通知里的会话 id 也来自命令行/磁盘，
          -- 一样可能带非法 UTF-8 —— 编码失败会让 `pcall(net.request, ...)` 之前就抛。
          body = safe_encode({ session = pinned_session, reason = "session.new" }),
          timeout = 2,
        })
      end
    end
  end
  local addr = type(flags.serve) == "string" and flags.serve or "127.0.0.1:8765"
  -- **必须 pcall**：host.serve 在端口被占用时是抛错（Windows os error 10048），
  -- 不是返回 nil。以前这里没包，用户拿到的是 Rust 的一串 `Error: runtime error:
  -- binding … 10048` + 栈回溯，看不出"是端口被占了"也看不出怎么办。同一个文件
  -- 里的 M.window（:256）早就包了 pcall 并给出可读提示 —— 这里漏了。
  local ok_bind, port = pcall(host.serve, { addr = addr, dist = flags.dist or "ui/dist" })
  local why = ok_bind and nil or tostring(port)
  if ok_bind and not port then why = "宿主没给出端口" end
  -- 没钉住会话 = 这个进程是入口：把回灌地址与口令写给工作进程用。
  if not (ok_bind and port) then
    -- 分两类说：端口被占用（有救法）、地址写错了（有写法）。混成一句"起不了"
    -- 会把两种完全不同的事变成同一条要猜的消息。
    local in_use = type(why) == "string" and (why:find("10048", 1, true) or why:find("already in use", 1, true)
      or why:find("Address already in use", 1, true) or why:find("addrinuse", 1, true))
    if in_use then
      io.stderr:write(("cli.main: %s 已被别的进程占用。\n"):format(addr))
      io.stderr:write("  换个端口：ngu --serve 127.0.0.1:<别的端口>\n")
      io.stderr:write("  或者查是谁占着：netstat -ano | findstr LISTENING | findstr <端口>\n")
    elseif type(why) == "string" and (why:find("invalid socket address", 1, true)
      or why:find("failed to lookup", 1, true) or why:find("invalid", 1, true)) then
      io.stderr:write(("cli.main: %q 不是可用的监听地址。\n"):format(addr))
      io.stderr:write("  写法是 <主机>:<端口>，例：127.0.0.1:8765 或 0.0.0.0:8088\n")
    else
      io.stderr:write(("cli.main: 起不了 HTTP 服务 %s：%s\n"):format(addr, tostring(why)))
    end
    return 1
  end

  -- 入口地址写进本进程环境：工作进程继承它，状态变了就 POST /api/internal/changed。
  -- 只在**入口**写（pinned_session == nil）：工作进程自己也走 M.serve，如果无条件写，
  -- 它会把继承来的入口地址覆盖成自己的端口（实测 base=http://127.0.0.1:63196），
  -- 于是通知 POST 给了自己，壳永远收不到。
  if pinned_session == nil and type(host.setenv) == "function" then
    pcall(host.setenv, "NGU_ENTRY_URL", ("http://127.0.0.1:%d"):format(port))
  end

  -- 事件只进本进程的 bus；小前端（iframe）直连它的 /events。

  -- 打的是**实际绑定的地址**，不是写死的 127.0.0.1：`--serve 0.0.0.0:8088`（README
  -- 里 systemd 那条）以前打印"服务在 http://127.0.0.1:8088/"，看输出的人以为只
  -- 听了本机，另一边手机上却连不上。监听全部网卡时把"本机怎么开"和"别的机器怎么
  -- 连"分开说，一句话能对上两个场景。
  local host_part, port_part = tostring(addr):match("^(.*):(%d+)$")
  local shown_host = (type(host_part) == "string" and host_part ~= "" and host_part ~= "0.0.0.0"
    and host_part ~= "[::]" and host_part ~= "::") and host_part or "127.0.0.1"
  print(("服务在 http://%s:%d/"):format(shown_host, port))
  if shown_host == "127.0.0.1" and type(host_part) == "string"
    and (host_part == "0.0.0.0" or host_part == "[::]" or host_part == "::") then
    print(("  已监听全部网卡（%s）：别的机器用 http://<这台机器的地址>:%d/"):format(addr, port))
  end
  print("Ctrl+C 结束")

  -- 工作进程空闲退出：入口（worker_mode=false）永远不退出。
  -- 超时默认 900 秒；settings.json 的 worker_idle_secs 可改；测试时用
  -- NGU_WORKER_IDLE_SECS 环境变量直接顶掉设置。
  local worker_mode = type(host.env) == "function" and host.env("NGU_WORKER") == "1"
  local idle_limit = 0
  if worker_mode then
    idle_limit = 900
    local text = type(host.fs) == "table" and type(host.fs.read) == "function"
      and host.fs.read(host.home .. "/settings.json") or nil
    if type(text) == "string" then
      local okd, doc = pcall(host.json_decode, text:gsub("^\239\187\191", ""))
      if okd and type(doc) == "table" and tonumber(doc.worker_idle_secs) then
        idle_limit = tonumber(doc.worker_idle_secs)
      end
    end
    local from_env = tonumber(type(host.env) == "function" and host.env("NGU_WORKER_IDLE_SECS") or "")
    if from_env and from_env >= 1 then idle_limit = from_env end
    if idle_limit < 10 then idle_limit = 10 end
  end

  -- 启动时先发一次：第一个打开页面的人不该看到空列表。
  M.publish()
  M.publish_packs()
  M.publish_settings()
  M.publish_installed()

  -- 等活的时候把等待交给宿主的条件变量（`Queue::take` 里是 `wait_timeout`），
  -- 而不是自己 while 空转：宿主的实现里，等 0 毫秒就是立刻返回，于是这个循环
  -- 会以 CPU 能做到的最快速度重复问"有活吗"——实测空闲时占满一个核。
  -- 500 毫秒只是"没有活时最长睡多久"，有活立刻醒，所以它不影响响应速度。
  -- 上一轮推上去的 `settings_error` 结论（见循环末尾那句：变了就重推一次快照）。
  local last_settings_error = M.settings_error
  while true do
    -- 每轮先把界面提交的设置/启停写完：改了，这一轮就该用新值。
    M.drain_settings(0)
    M.drain_packs(0)
    -- 兜底重推：清单是**快照**（running / streaming 都从 `.running` / `.partial` 标记算出来，
    -- 见 session/list.lua），而这些标记会被那个对话**自己的进程**随时写出/删掉 —— 包括
    -- 别人起的进程（server-ops 的 `ngu-conversation start`）。正常路径是事件触发（下面那条），
    -- 这一条只兜住"外部 CLI 直接改盘、没人通知入口"：每 20 圈（约 10 秒）重推一次。
    -- 注意别指望 port / endpoint：清单里本来就没有端口这一列，端口的事在 workers.json
    -- （见 host/registry.rs）与 /api/procs。
    publish_tick = publish_tick + 1
    -- 触发式重推：脏位来自工作进程（或自己那一轮）的 POST；置了才重推，
    -- 并 emit 一条 sessions.changed → 壳的 EventSource 立刻去取列表。
    if type(host.sessions_dirty) == "function" and host.sessions_dirty() then
      M.publish()
      if type(host.emit) == "function" then
        pcall(host.emit, host.json_encode({ ev = "sessions.changed" }))
      end
    end
    -- 兜底那一条（见上）。
    if publish_tick % 20 == 0 then
      M.publish()
    end

    -- 核心不派子代理：这一轮在本进程里跑。
    --
    -- 子进程那套（serve/isolate.lua、agent.spawn）是**给包做子代理**用的：
    -- 一个包可以让别的对话当它的子代理，或者让自己成为别人的子代理。
    -- 把它放进核心循环，就把"平等实例"变成了"上下级" —— 那是错的位置。
    --
    -- **必须 pcall**：这个循环是 `--serve` 进程的命。以前这里是裸调，一抛就整进程
    -- 退 —— 实测一份截断的 settings.json 让服务在 3 秒内消失、端口空掉（用户看到
    -- 的是"服务没了"，而正确行为是"这一轮跳过 + 一行说明"）。`settings_for` 现在
    -- 自己兜住了 `settings.load`，但 `handle_prompt` 里还调 llm / tools / 包 ——
    -- 那些也都是会抛的，同样不该把服务带走。
    local turned, turn_err = pcall(M.handle_prompt, flags, 500)
    if not turned then
      -- 同一类错只打一次（每 0.5 秒一轮，一份一直坏着的文件会说几百遍）。
      report_once("[serve] 这一轮出错（服务继续跑）", turn_err)
    end
    -- 设置文件读不出来时**也说一句**：`settings_for` 现在不抛了（抛会把服务带走），
    -- 但那样一来坏文件就静默了 —— 用户只看到"设置页一片默认值"。这一行是那件事
    -- 唯一的出口（同一句话只打一次；文件修好之后 M.settings_error 会变 nil，下次
    -- 再坏还会重新说一遍）。
    if M.settings_error then
      report_once("[serve] 读不了设置（服务继续跑；盘上那份一个字没动）", M.settings_error)
    end
    -- 那句原因变了（坏了 → 修好了 → 又坏了）就重推一次快照：界面上的
    -- `settings_error` 不能停在旧结论上 —— 文件修好之后还挂着"读不了设置"，
    -- 看的人只会以为自己的修复没生效。
    if M.settings_error ~= last_settings_error then
      last_settings_error = M.settings_error
      local pushed = pcall(M.publish_settings)
      if not pushed then
        io.stderr:write("[serve] 推设置快照失败（服务继续跑）\n")
      end
    end

    -- 后台作业/子代理完成自动回传（回合外）：结算的 notify 作业 → 合成一条提示，
    -- POST 给自己的 /api/prompt，让这个会话自动开下一轮。
    -- 钉住的进程只认自己的会话；入口（没钉住）才按作业 owner 的 session 转。
    local jobsmod = package.loaded["tools.jobs"]
    if type(jobsmod) == "table" and type(jobsmod.take) == "function"
      and type(host.net) == "table" and type(host.net.request) == "function" then
      local scope_filter = pinned_session ~= nil and { session = pinned_session } or {}
      local okw, wakes = pcall(jobsmod.take, scope_filter)
      if okw and type(wakes) == "table" then
        for _, one in ipairs(wakes) do
          local body = { text = one.text }
          if type(one.session) == "string" and one.session ~= "" then body.session = one.session end
          local okp, sent = pcall(host.net.request, {
            url = ("http://127.0.0.1:%d/api/prompt"):format(port),
            method = "POST",
            headers = { { "content-type", "application/json" } },
            -- 作业输出是子进程的原样字节（可以是非法 UTF-8）：encode 是实参，在
            -- pcall 之前就求值了 —— 一抛就是"后台作业回传把服务打死"。
            body = safe_encode(body),
            timeout = 2,
          })
          if not okp or sent == nil then
            io.stderr:write("[jobs] 自动回传唤醒失败：" .. tostring(sent) .. "\n")
          end
        end
      end
    end

    -- 工作进程空闲退出：能走到这一行说明没有回合在跑（handle_prompt 是阻塞的，
    -- 回合跑在它里面）；SSE 客户端为 0（shell 隐藏/关掉 iframe 后会断开）且
    -- idle_limit 秒内没有收到任何 HTTP 请求 → 自己退。下次点开/发消息入口会
    -- 再起一份。入口进程（worker_mode=false）不受影响。
    if worker_mode and idle_limit > 0 and type(host.idle_secs) == "function" then
      local idle = tonumber(host.idle_secs()) or 0
      local clients = type(host.sse_clients) == "function" and (tonumber(host.sse_clients()) or 0) or 0
      if idle >= idle_limit and clients == 0 then
        io.stderr:write(("工作进程空闲 %d 秒，退出。\n"):format(idle))
        return 0
      end
    end
  end
end


--- 从队列取一条消息，交给子进程跑一轮。返回 true 表示这一轮已被处理。
---
--- 没有消息时立刻返回 false（调用方回退到进程内的阻塞取队列），所以空闲时
--- 仍然是一秒一次的等待，不会空转。
function M.handle_isolated(isolate, flags)
  if type(host.next_prompt) ~= "function" then return false end
  local raw = host.next_prompt(0)
  if type(raw) ~= "string" then return false end
  local ok, body = pcall(host.json_decode, raw)
  if not ok or type(body) ~= "table" or type(body.text) ~= "string" then return false end
  local ran, why = isolate.run_turn(flags, body, 600000)
  if not ran then
    io.stderr:write("[isolate] 这一轮没能在子进程里跑：" .. tostring(why) .. "（回退到进程内）\n")
    -- 已经出队了：把消息塞回去，交给进程内那条路
    if type(host.push_prompt) == "function" then host.push_prompt(raw) end
    return false
  end
  M.publish()
  M.publish_packs()
  return true
end

--- `ngu sessions`：列会话（最近的在前）。只读 `session.list`，不引入任何新逻辑。
---
--- 位置参数是过滤词：`ngu sessions delegate` 只看 id/标题里含这个词的。加过滤是因为
--- 一个用了一阵的 home 有几百条会话（实测 389 个），整份倒出来翻不动。
local function list_sessions(positionals)
  local list = need("session.list")
  local rows, err = list.list(host.home)
  if not rows then
    io.stderr:write(tostring(err), "\n")
    return 1
  end
  local needle = type(positionals[1]) == "string" and positionals[1]:lower() or nil
  local shown = 0
  for _, row in ipairs(rows) do
    local id = tostring(row.id or "")
    local title = tostring(row.title or "")
    if needle == nil or id:lower():find(needle, 1, true) or title:lower():find(needle, 1, true) then
      shown = shown + 1
      -- 标记列：running 是那个对话的进程写的（session.start/end），不是探活。
      -- 空对话也要列（看上去"没建出来"的那种），所以有一个专门的标记。
      print(("%-46s %6s %s %s"):format(id:sub(1, 46),
        type(row.messages) == "number" and tostring(row.messages) or "-",
        row.running and "*" or (row.empty and "·" or " "),
        -- 标题截断按**字符**不按字节：标题是中文时 `sub(1, 60)` 会切在某个字中间，
        -- 终端上留下一个乱码字（实测每行末尾都有）。id 是 ASCII，按字节切没问题。
        utf8_head(title:gsub("%s+", " "), 60)))
    end
  end
  if shown == 0 then
    print(needle and ("没有含 %q 的会话"):format(needle) or "（还没有会话：ngu --new-session -p \"…\" 开一个）")
  else
    -- 图例只在真的出现时才印：空 home 下印一行图例只是噪声。
    io.stdout:write(("— %d 条（* 在跑 · 空对话）\n"):format(shown))
  end
  return 0
end

--- `ngu stats`：一句话的规模。同样只读 `session.list` 的输出。
local function stats_sessions()
  local list = need("session.list")
  local rows, err = list.list(host.home)
  if not rows then
    io.stderr:write(tostring(err), "\n")
    return 1
  end
  local messages, running, empty, newest = 0, 0, 0, nil
  for _, row in ipairs(rows) do
    messages = messages + (type(row.messages) == "number" and row.messages or 0)
    if row.running then running = running + 1 end
    if row.empty then empty = empty + 1 end
    local at = type(row.updated_at) == "string" and row.updated_at or nil
    if at ~= nil and (newest == nil or at > newest) then newest = at end
  end
  print(("会话：%d 条（在跑 %d，空对话 %d）"):format(#rows, running, empty))
  print(("消息：约 %d 条"):format(messages))
  print(("最近更新：%s"):format(newest or "（还没有）"))
  local packs = package.loaded["pack.ledger"]
  if type(packs) == "table" and type(packs.entries) == "function" then
    local ok, entries = pcall(packs.entries, {})
    if ok and type(entries) == "table" then
      local n = 0
      for _ in pairs(entries) do n = n + 1 end
      print(("包：装了 %d 个（ngu pack list 看详情）"):format(n))
    end
  end
  return 0
end

--- 装配并跑一次对话。返回退出码。
function M.run(argv)
  local args = need("cli.args")

  local ok_args, parsed = pcall(args.args, argv)
  if not ok_args then
    io.stderr:write(tostring(parsed), "\n")
    return 2
  end

  -- `-H=<dir>` 这种写法：宿主（host/main.rs）只认 `-H <dir>` 和 `--home=<dir>`，
  -- 不认 `-H=dir`。内核这一侧把它当 `home` 收下了，于是"参数被接受了、home 却没
  -- 变" —— 光标看起来正常、跑起来却是另一个 home（实测 `-H=$H config get` 读到的
  -- 是真 home 的值）。这里不猜，直接说清哪边不支持（改宿主要编译，而这是纯提示）。
  for _, token in ipairs(argv or {}) do
    if token == "-H" then break end
    if type(token) == "string" and token:sub(1, 3) == "-H=" then
      io.stderr:write(("[warn] %s 这种写法宿主不认：home 没变（还是 %s）。\n")
        :format(token, tostring(host.home)))
      io.stderr:write("       请写成 -H <dir> 或 --home=<dir>（这两种宿主都收）\n")
      break
    end
  end

  -- `--new-session` 明确要新的一份时，忽略 `--session`。
  --
  -- 以前这个旗子只被解析、没人读，于是"我要开新会话"实际是往旧会话里继续写 ——
  -- 而那看起来完全正常，只是历史莫名其妙地接上了。
  if parsed.flags and parsed.flags.new_session then parsed.flags.session = nil end

  -- `--cwd`：先把进程的当前目录换掉，后面所有相对路径都按它解析。
  -- 失败要说出来：给了一个不存在的目录，不该看起来像"它跑在别处"。
  local cwd = parsed.flags and parsed.flags.cwd
  if type(cwd) == "string" and cwd ~= "" then
    local moved, why = host.fs.chdir(cwd)
    if not moved then
      io.stderr:write(("[warn] --cwd %s 换不了目录：%s\n"):format(cwd, tostring(why)))
    end
  end

  if parsed.command == "version" then
    print(("ngu 0.1.0 / %s / %s-%s"):format(_VERSION, host.os, host.arch))
    return 0
  end

  -- `--help` / `-h`：以前它被 args 收下、但没人读 —— 于是 `ngu --help` 没有命令、
  -- 没有问题，直接掉进「开窗口」那条路，在没有桌面的环境里挂住（实测两个
  -- `ngu.exe --help` 进程一直挂着）。这里把它真的打出来：谁在承诺就得谁兑现。
  if parsed.flags and (parsed.flags.help or parsed.flags.h) then
    print([[
ngu —— 单个 exe 的 AI 对话 Agent（Rust 宿主 + Lua 5.5 内核 + 一个小界面）

用法:
  ngu                                  开窗口（双击启动那条路）
  ngu --serve [地址]                    起服务：默认 127.0.0.1:8765
      例: ngu --serve 0.0.0.0:8088
  ngu --serve 127.0.0.1:8792 --session <id>   一个对话一个工作进程（工作进程自己用）
  ngu --new-session -p "问题" [--json]   命令行跑一轮（--json 一行一个事件）
  ngu --session <id> -p "问题"           往已有对话里继续
  ngu --script <file.lua>               拿内核跑一个 Lua 探针（语法检查/调试）
  ngu routes [--refresh]                看当前路由 + 拉 /models 清单
  ngu doctor                            自检（home / 设置 / 包 / 网络）
  ngu pack <子命令>                      看/改某段对话看得见哪些包
  ngu config <子命令>                    看/改设置
  ngu --window <url> [--port <n>]       只开窗口指向一个已经在跑的地址

常用旗子:
  --home <dir>        home 目录（会话/设置/包/索引都从它派生；默认 ~/.nguruvilu）
  -m, --model <名>    换模型（覆盖设置）
  --provider <id>     换供应商（见 routes / delegate_models）
  --base-url <url>    换网关地址
  --api-key <key>     换密钥（不要写进日志/仓库）
  --packs all|none|<a,b>   这一段对话看得见哪些包
  --reasoning_effort <max|high|medium|low>  思考强度
  --cwd <dir>         换进程当前目录
  --system <文本>     直接顶掉拼出来的系统提示词
  --bare              不给包
  --json              一行一个事件（给程序看的）
  --quiet             少打日志
  -v, --version       版本
  -h, --help          这份帮助

环境变量:
  NGU_HOME            同 --home          NGU_LUA         内核目录（改内核不用重编）
  NGU_MODEL / NGU_BASE_URL / NGU_PROVIDER   同对应旗子
  NGU_API_KEY            没人指定 key 时兜底

文档: README.md（用法/目录/架构）、AGENTS.md（改代码时要守的规矩）]])
    return 0
  end

  -- 设置相关。这两条必须排在窗口和 `-p` 之前：它们不跑对话，掉了进去就会
  -- 报"没有问题可答"，而那看起来像命令没写对，其实是没有实现。
  if parsed.command == "config" then
    return need("cli.config").run(parsed.positionals or {}, parsed.flags)
  end

  if parsed.command == "doctor" then
    return need("cli.doctor").run(parsed.flags)
  end

  -- `pack` 是唯一一条既不改设置、也不跑对话的命令：它改的是"哪段对话看得见哪个包"。
  -- 排在窗口和 `-p` 之前，原因和 config/doctor 一样——掉的进去就是一句"没有问题可答"。
  if parsed.command == "pack" then
    return need("cli.pack").run(parsed.positionals or {}, parsed.flags)
  end

  -- `routes`：看/拉模型清单（模型名一直在变，能问 /models 就别手输）。
  if parsed.command == "routes" then
    return need("cli.routes").run(parsed.positionals or {}, parsed.flags)
  end

  -- `sessions` / `stats`：`args.lua` 的 COMMANDS 表里一直有这两个名字，但这边没有
  -- 任何分支 —— 于是 `ngu sessions` 掉进下面那条"没有命令"的判断里，再往下走到
  -- `io.stdin:read("a")` 上**挂住**（实测 8 秒不动、什么都不打印）。既然表里承诺了
  -- 这两个词，就得有一条路接住它；这里都只读现成的 `session.list`，不引入新逻辑。
  if parsed.command == "sessions" then
    return list_sessions(parsed.positionals or {})
  end
  if parsed.command == "stats" then
    return stats_sessions()
  end

  -- `run`：`ngu run fix the bug` 就是 `ngu -p "fix the bug"`。这个词一直在 COMMANDS 里
  -- 却没有分支 —— 于是它掉到底下那条把 prompt 交给 stdin 的路，打印一句
  -- "没有问题可答"（实测）。位置参数拼成提示词之后，剩下的路和 `-p` 一模一样。
  if parsed.command == "run" then
    local words = parsed.positionals or {}
    if #words == 0 then
      io.stderr:write("用法：ngu run <问题…>      也可以 ngu -p \"问题\"\n")
      return 2
    end
    parsed.flags.prompt = table.concat(words, " ")
  end

  -- `--serve` 是另一条路：不跑一轮对话，起服务让浏览器连上来。
  if parsed.flags.serve ~= nil then
    return M.serve(parsed.flags)
  end

  -- 没有命令、没有问题、没有 `--serve`：开窗口。
  --
  -- 这是双击启动走的那条路。窗口是套在 loopback 地址上的一层壳，所以界面和
  -- 浏览器里看到的是同一份东西，不存在"窗口版和网页版行为不同"这种问题。
  if parsed.flags.prompt == nil and parsed.command == nil then
    return M.window(parsed.flags)
  end

  local get = settings_for(parsed.flags)
  -- 一次性命令（`-p` / `--json`）遇坏 settings.json：**照 `config` 的语义退 1**。
  --
  -- 为什么不跟 `--serve` 一样继续跑：这条路会真的发一次请求、把结果打到 stdout。
  -- 读的是默认值（没有 key、没有 base_url）却装作成功了，脚本那边只会把"没回复"
  -- 当成模型的问题。退 1 + 一句人话，让调用方知道是配置坏了、该改哪。
  -- 文件仍然一个字没动（load 失败不触发任何写路径）。
  if M.settings_error then
    io.stderr:write(M.settings_error .. "\n")
    io.stderr:write("cli.main: 设置文件读不出来，这次请求没有发出去（文件原样没动）。看 `ngu doctor`。\n")
    return 1
  end

  local prompt = parsed.flags.prompt
  if prompt == nil or prompt == "-" then
    prompt = io.stdin:read("a")
  end
  if prompt == nil or prompt == "" then
    io.stderr:write("cli.main: 没有问题可答（用 -p 或从 stdin 给）\n")
    return 2
  end

  local runner = need("cli.run")

  -- `--json` 走另一条渲染路：一行一个事件，stdout 只留给它们。
  --
  -- 派子代理的程序要的是 session_id 和结果，不是给人看的排版。没有这条，
  -- 调用方只能正则去刮 `session xxx closed` 那种句子，而那正是刚才两个
  -- worker 拿不到 session 的原因 —— 它们连这句话都没等到。
  local sink
  if parsed.flags.json then
    -- 一行一个事件，而不是一行一个人看的排版：调用方（派子代理的程序）按行解析。
    -- 模型/工具的原样文本可以带非法 UTF-8（半个汉字），`host.json_encode` 遇到它
    -- 是**抛错** —— 这里以前是裸调，那一抛会打断整轮并把栈回溯混进 stdout 的
    -- 事件流里。`safe_encode` 编不出来会退一条只剩 ev 的替身，流仍是合法 JSONL。
    sink = function(event)
      io.stdout:write(safe_encode(event), "\n")
      io.stdout:flush()
    end
  end

  local result = runner.run {
    prompt = prompt,
    session = parsed.flags.session,
    settings = get,
    deps = {
      message = need("message"),
      llm = need("llm"),
      -- 一元模式（-p）也要带上会话：隔离调度的子进程走的就是这条路，
    -- 不带的话它拿不到 sessions/<id>/settings.json 的 packs。
    tools = tools_for(parsed.flags, parsed.flags.session),
      ["session.append"] = need("session.append"),
    },
    -- 函数而不是字符串：`agent.loop` 在包集合变化时会再问一次（对话中途换包）。
    -- 必须带上 flags —— `system_for` 靠它读 `--system`（以前这行只传了 get：
    -- 一元 -p 模式下 `--system <文本>` 被解析、被接受、然后完全无效）。
    system = function() return system_for(get, parsed.flags) end,
    model = get("model"),
    -- 代际号变了就重建工具表：`tools_for` 会 reset 再重新装一遍包的工具。
    refresh = function() tools_for(parsed.flags, parsed.flags.session) end,
    on_event = sink,
    quiet = parsed.flags.json == true,
  }
  -- 一次性 CLI 跑完就把包起的服务器收掉：中继进程攥着控制台，
  -- 让命令"打完了却退不出去"。--serve / 窗口不这么干，它们的服务器要活着。
  local client = package.loaded["mcp.client"]
  if type(client) == "table" and type(client.stop_all) == "function" then
    pcall(client.stop_all)
  end

  return type(result) == "number" and result or 0
end

return M