-- 跑一轮：把内核装配成一个 agent、跑、把事件交给 cli.render、看到 renewed 就立刻再跑。
--
-- 兄弟模块一律从 `package.loaded` 取（契约 §2）：装配点是 init.lua，这里只消费它装好
-- 的那张网，于是任何模块被包换掉之后，下一轮跑的就是新的那一份。

local M = {}

local function loaded(name)
  local module = package.loaded[name]
  if module == nil then
    error(("cli.run: 内核没加载 %q（装配在 lua/init.lua，本文件不 require 兄弟模块）")
      :format(name), 0)
  end
  return module
end

-- 循环把 nil 的工具表当成"这个会话没有工具"，但空的落盘钩子只是静默不写：一轮
-- 对话白跑还没人看得出来，所以那一个必须在装配时就要求到。
local function deps_of()
  return {
    message = loaded("message"),
    llm = loaded("llm"),
    tools = package.loaded["tools"] or package.loaded["tools.registry"],
    ["session.append"] = loaded("session.append"),
  }
end

-- settings 可能是模块、一张表或一个查询函数。只在没给的时候读盘：给了的那一份可能
-- 已经带着命令行层，再 load 一次会把它冲掉。
local function getter(settings)
  if settings == nil then
    local module = loaded("settings")
    module.load(host.home)
    settings = module
  end
  if type(settings) == "function" then
    return settings
  end
  if type(settings) ~= "table" then
    error(("cli.run: settings 只能是模块、表或函数，收到 %s"):format(type(settings)), 3)
  end
  if type(settings.read) == "function" then
    return function(key) return settings.read(key) end
  end
  return function(key) return settings[key] end
end

local function session_of(opts, get)
  local given = opts.session
  if type(given) == "table" then
    if type(given.id) ~= "string" or given.id == "" then
      error("cli.run: 传进来的会话没有 id", 3)
    end
    if type(given.messages) ~= "table" then given.messages = {} end
    return given
  end
  local module = loaded("session")
  if given == nil then
    local made, err = module.new { model = get("model") }
    if not made then
      error(("cli.run: 建不了会话：%s"):format(tostring(err)), 3)
    end
    return made
  end
  if type(given) ~= "string" or given == "" then
    error(("cli.run: session 要么是会话 id，要么是会话表，收到 %s"):format(type(given)), 3)
  end
    local found, loaded_session = pcall(module.load, given)
    if found and type(loaded_session) == "table" then return loaded_session end
    -- 这个 id 还没有会话文件：建一个用这个 id 的会话。
    --
    -- 一条对话一个进程之后，入口会把"这条对话的请求"转给它自己的进程；如果这是
    -- 一条新对话，那个进程手里只有一个 id，文件还不存在。这里直接报错的话，新对话
    -- 在它自己的进程里永远开不起来（实测：`session.load: 没有会话 relay-test-2`）。
    local made, err = module.new { model = get("model"), id = given }
    if not made then
      error(("cli.run: 建不了会话 %s：%s"):format(given, tostring(err)), 3)
    end
    return made
end

-- 宿主没有 isatty。Windows 上管道和重定向都是可 seek 的文件，"seek 到末尾拿到长度"
-- 就是"stdin 接着数据"，控制台是 0；POSIX 上终端和管道都不可 seek，只有显式的 `-`
-- 才敢读——不然 `ngu` 在真终端里会一直等到 EOF（缺口写在交付报告里）。
local function stdin_text(explicit)
  local size = io.stdin:seek("end")
  if size == nil and not explicit then return nil end
  if size == 0 then return nil end
  if size ~= nil then io.stdin:seek("set", 0) end
  local text = io.stdin:read("a")
  if type(text) ~= "string" then return nil end
  text = text:gsub("^%s+", ""):gsub("%s+$", "")
  return text ~= "" and text or nil
end

local function prompt_of(opts)
  local given = opts.prompt
  if given ~= nil and type(given) ~= "string" then
    error(("cli.run: prompt 只能是字符串，收到 %s"):format(type(given)), 3)
  end
  if given ~= nil and given ~= "" and given ~= "-" then
    return given
  end
  local text = stdin_text(given == "-")
  if text == nil and given == "-" then
    error("cli.run: 提示词写成 - 要读 stdin，而 stdin 是空的", 3)
  end
  return text
end

-- 续跑不设上限：预算属于包（契约 §5.7、§7），内核自己数轮数就是旧版那 150 次请求
-- 的来源。停只有两个来源，而两个都由循环自己报上来。
local function turns(session, prompt, opts, get, events)
  local agent, deps = loaded("agent"), deps_of()
  while true do
    local outcome = agent.run {
      session = session, prompt = prompt, settings = get, system = opts.system,
      -- `cancel` 必须一路穿到循环里：它在每一帧和每个工具之间问一次，是"停止"
      -- 唯一的入口。少了这一行，按停止只是让宿主那块内存变成 true，没人读它。
      cancel = opts.cancel, deps = deps, on_event = events,
    }
    if outcome.stop == "cancel" then
      return 130
    end
    -- 不把 renewed 转成事件：契约 §4.2 说 CLI 只消费事件、不生产（这里也不该有
    -- 一条只有终端看得见、前端看不见的"重开"）。
    if not outcome.renewed then
      return 0
    end
    -- 提示词只进第一回合：重开的是同一个会话，再喂一遍就成了第二个人在说话。
    prompt = nil
  end
end

local function execute(opts)
  local render = loaded("cli.render")
  local get = getter(opts.settings)
  local session = session_of(opts, get)
  local prompt = prompt_of(opts)
  if prompt == nil and #session.messages == 0 then
    error("cli.run: 没有提示词（-p 没给，stdin 也是空的）", 3)
  end
  -- 调用方给的那一份也要收到：命令行只要终端输出，`--serve` 还要把它推给浏览器。
  -- 两条路都走同一个事件，前端和终端才不会各看到一半。
  --
  -- `quiet` 是给 `--json` 用的：stdout 已经被事件流占满，再往里写一行给人看的
  -- 排版，就把那行 JSON 劈成两半了。
  local given = opts.on_event

  -- 正在流式的内容也落盘：sessions/<id>/partial.json。
  --
  -- 会话文件是"每一步结束"才追加的，所以正在吐出来的那段只活在内存里 ——
  -- 切走再切回来（或刷新、或换一台设备看）就没了，看着像"工作被终止"。
  -- 界面以前靠内存缓存补这段，那是权宜之计：换个客户端就没有。写进文件，
  -- 谁读都对。每 ~400ms 落一次，别为了流式把磁盘打满。
  local live_text, live_thinking = "", ""
  local live_at = 0
  local partial_path = host.home .. "/sessions/" .. session.id .. "/partial.json"
  local partial_dir = host.home .. "/sessions/" .. session.id
  local dir_ready = false
  -- 不再写 partial.json：小前端（iframe）不被卸载，流式正文一直在它自己的 DOM 里，
  -- "切走再切回来/刷新丢正文"的毛病在壳+iframe 之后就不存在了（原来靠这个文件补）。
  local function flush_partial()
    return
  end
  local function flush_partial_unused()
    if live_text == "" and live_thinking == "" then return end
    -- 新会话的 sessions/<id>/ 目录可能还不存在（只有写设置或 endpoint 时才建），
    -- 直接写会静默失败 —— 实测服务器上 partial.json 一直不出现，本地因为目录早就有。
    if not dir_ready and type(host.fs.mkdirp) == "function" then
      pcall(host.fs.mkdirp, partial_dir)
      dir_ready = true
    end
    local ok, text = pcall(host.json_encode, {
      text = live_text, thinking = live_thinking, at = os.time(),
    })
    if ok and type(text) == "string" then pcall(host.fs.write, partial_path, text) end
  end
  -- 会话结束：把 partial.json 标成 done 并**留在磁盘上**（用户要的是"永久"）。
  --
  -- 读的人靠 done 判断"这条只是正在流式的草稿"还是"已经收尾的记录"；
  -- 不收尾的话每次读会话都会多出一条重复的 live 消息。
  local function close_partial()
    if not host.fs.exists(partial_path) then return end
    if type(host.fs.mkdirp) == "function" then pcall(host.fs.mkdirp, partial_dir) end
    local ok, text = pcall(host.json_encode, {
      text = live_text, thinking = live_thinking,
      at = os.time(), done = true,
    })
    if ok and type(text) == "string" then pcall(host.fs.write, partial_path, text) end
  end

  local events = function(ev)
    if type(ev) == "table" then
      if ev.ev == "text" and type(ev.delta) == "string" then
        live_text = live_text .. ev.delta
      elseif ev.ev == "thinking" and type(ev.delta) == "string" then
        live_thinking = live_thinking .. ev.delta
      elseif ev.ev == "session.end" then
        close_partial()
      end
      local now = os.clock()
      if now - live_at > 0.4 then
        live_at = now
        flush_partial()
      end
    end
    if type(given) == "function" then
      given(ev)
    end
    if not opts.quiet then
      render.event(ev)
    end
  end
  -- 这一段对话的 id 写进 state：包的分层（`pack.scope`）靠它决定读哪一层的账本、
  -- 看哪一层的停用标记。写在这里而不是 `session.new`，是因为一个会话被 `--session`
  -- 续跑时并没有走 new——而"当前是哪一段对话"的答案在这两种情况下都一样。
  --
  -- 同时给 `NGU_SESSION`：子代理是另一个进程，state 传不过去，而它继承环境变量。
  local state = package.loaded["state"]
  if type(state) == "table" and type(state.write) == "function" then
    pcall(state.write, "session.current", session.id)
  end
  if type(host.setenv) == "function" then
    pcall(host.setenv, "NGU_SESSION", session.id)
  end

  events { ev = "session.start", session = session.id, model = session.model }
  local code = turns(session, prompt, opts, get, events)
  events { ev = "session.end", session = session.id }
  close_partial()
  return code
end

--- 装配、跑、把事件交出去；返回进程该用的退出码。
---
--- 只回一个数字，不自己退：`host.proc.exit` 之前要刷状态和日志，那一步归 cli.main，
--- 一个能顺手调它的地方多了就迟早有人绕开落盘。
function M.run(opts)
  if type(opts) ~= "table" then
    error(("cli.run: 需要 { prompt, session, settings }，收到 %s"):format(type(opts)), 2)
  end
  local ok, result = pcall(execute, opts)
  if ok then return result end
  io.stderr:write(tostring(result), "\n")
  io.stderr:flush()
  return 1
end

return M
