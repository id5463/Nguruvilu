-- 命令行 → `{command, flags, positionals}`。
--
-- # 为什么每个旗子都要在这张表里报名
--
-- 只靠词法分不出 `--json run`（run 是子命令）和 `--model glm`（glm 是值）：
-- 前者把 run 当值吃掉、后者把 glm 当子命令。两种猜错都不声不响，所以开关与
-- 取值分别写在 BOOL / VALUE 两处，没报名的长旗子直接报错——一个拼错的旗子
-- 不该变成一句提示词，也不该被静默忽略。

local M = {}

local COMMANDS = {
  "run", "sessions", "stats", "version", "config", "pack", "routes", "doctor",
}

local IS_COMMAND = {}
for _, name in ipairs(COMMANDS) do IS_COMMAND[name] = true end

-- 值为 true 的可以重复出现，存成数组（`--skill-dir a --skill-dir b`）。
-- 只收**真有人读**的旗子。
--
-- 解析一个没有人读的旗子不是"留着以后用"，是**承诺一个做不到的东西**：用户给了
-- `--max-steps 5`，程序接受了，然后完全无视它 —— 而那种静默比报错贵得多。
-- 所以下面少掉的四个是故意的：max_steps（预算属于包，契约 §5.7）、assembly
-- （装配清单由账本和 pack.load 决定）、into（装到哪层由 --scope 决定）、
-- format（输出形状由 --json 决定）。
local VALUE = {
  prompt = false, packs = false, model = false, base_url = false,
  api_key = false, session = false, system = false,
  cwd = false, home = false, skill_dir = true, reasoning_effort = false,
  delivery = false, persona = false, cache_policy = false,
  out = false, platform = false,
  limit = false, prices = false, serve = false, dist = false,
  -- `--window <url>`：只开窗口指向这个地址（那个对话已经在别的进程/端口上跑）
  window = false,
  -- `--port <n>`：窗口模式监听哪个端口（默认 8765，稳定端口才好记住会话）
  port = false,
  -- `pack` 的两个层选择：`--scope global|session` 说动哪一层，`--session <id>` 说
  -- 是哪一段对话。后者是值（可重复出现，取最后一个），因为一段对话只有一个 id。
  scope = false, as = false,
  -- routes 用：选哪个供应商；--refresh 是开关（下面 BOOL）。
  provider = false,
}

local BOOL = {
  version = true, help = true, bare = true, new_session = true,
  json = true, quiet = true, git_snapshot = true, all = true,
  cost = true, pin = true, offline = true, delete = true,
  windows = true, verbose = true, refresh = true,
  -- `--serve` 必须带一个地址（`--serve` 后面没值直接报 `cli.args: --serve 需要一个值`
  -- 并以 2 退出，实测；默认 127.0.0.1:8765 的补法是 cli.main 在**有值**时的兜底，
  -- 不是"不给值也行"）。放在 VALUE 而不是 BOOL，正是为了让缺值能被 `value_for`
  -- 这一处统一拦住 —— 写成 BOOL 会得到一个 `--serve` 没有地址、谁也猜不出该听谁的。
}

-- `H = "home"` 与宿主的 `host/main.rs` 对齐：那边 `-H` 和 `--home` 一样收（它在
-- 起内核之前就要定下 home），而内核只认 `--home`，于是 `-H` 先被 Rust 收下、
-- 又被 Lua 拒掉成"未知短旗子 -H"——两处判据分裂，用户看不出哪边说了算。
-- 这里把 `-H` 也登记上，两边对同一个命令行得出同一个答案。
local SHORT = {
  p = "prompt", m = "model", s = "session", q = "quiet",
  o = "out", v = "version", h = "help", H = "home",
}

local function fail(fmt, ...)
  error("cli.args: " .. fmt:format(...), 0)
end

-- `--skill-dir` 与 `--skill_dir` 是同一个旗子：两种写法都有人写。
local function canonical(name)
  return (name:gsub("%-", "_"))
end

local function keep(flags, key, value)
  if VALUE[key] then
    local list = flags[key]
    if not list then
      list = {}
      flags[key] = list
    end
    list[#list + 1] = value
  else
    flags[key] = value
  end
end

-- 值可以写成 `--k=v`，也可以写在下一个参数里。结尾单独一个 `--model` 是错误，
-- 不是"空值"：静默当成空串会把一个漏掉的参数变成一次用空模型名的请求。
local function value_for(S, inline, display)
  if inline ~= nil then return inline end
  local nearby = S.argv[S.i + 1]
  if type(nearby) ~= "string" then
    fail("%s 需要一个值", display)
  end
  S.i = S.i + 1
  return nearby
end

local function long_flag(S, token)
  local name, inline = token:match("^%-%-([%w%-_]+)=(.*)$")
  if not name then name = token:match("^%-%-([%w%-_]+)$") end
  if not name then fail("看不懂的参数 %q", token) end
  local key = canonical(name)
  if BOOL[key] then
    if inline ~= nil then
      fail("--%s 是开关，不接值（收到 %q）", name, inline)
    end
    S.flags[key] = true
  elseif VALUE[key] ~= nil then
    keep(S.flags, key, value_for(S, inline, "--" .. name))
  else
    fail("未知旗子 --%s", name)
  end
end

local function short_flag(S, token)
  local letter, rest = token:match("^%-(%a)(.*)$")
  if not letter then fail("看不懂的参数 %q", token) end
  local key = SHORT[letter]
  if not key then fail("未知短旗子 -%s", letter) end
  local inline
  if rest ~= "" then
    -- `-qv` 和 `-phello` 都不收：哪种意思都说得通，猜错就悄悄少一个参数。
    if rest:sub(1, 1) ~= "=" then
      fail("短旗子只写 -%s value 或 -%s=value，收到 %q", letter, letter, token)
    end
    inline = rest:sub(2)
  end
  if BOOL[key] then
    if inline ~= nil then fail("-%s 是开关，不接值", letter) end
    S.flags[key] = true
  else
    keep(S.flags, key, value_for(S, inline, "-" .. letter))
  end
end

-- 子命令只认第一个词。后面的一律是位置参数（`run fix the bug` 的提示词就是
-- 三个词）。第一个词不是子命令就报错，而不是当成提示词：`ngu sesions` 拼错
-- 一个字，静默变成一句"sesions"的对话比报错难查得多。
local function word(S, token)
  -- 单独一个 `-` 是"读 stdin"的约定写法，不是旗子也不是子命令。
  if S.loose or token == "-" then
    S.positionals[#S.positionals + 1] = token
    return
  end
  if S.first == nil then
    S.first = token
    if IS_COMMAND[token] then
      S.command = token
      return
    end
    fail("未知子命令 %q（可用：%s）", token, table.concat(COMMANDS, " "))
  end
  S.positionals[#S.positionals + 1] = token
end

--- 把 `arg` 解析成子命令、旗子和位置参数。
---
--- 值一律保持字符串（`--max-steps 20` 得到 `"20"`）：本模块不知道哪个旗子要
--- 数字、哪个要路径，替调用方转一次类型只会在 `--session 007` 这种地方丢字符。
--- 返回 `{command = 名字或 nil, flags = 表, positionals = 表}`。
function M.args(argv)
  if type(argv) ~= "table" then
    fail("需要参数表，收到 %s", type(argv))
  end

  local S = { argv = argv, i = 1, command = nil, flags = {}, positionals = {} }
  local last = #argv

  while S.i <= last do
    local token = argv[S.i]
    if type(token) ~= "string" then
      fail("第 %d 个参数不是字符串：%s", S.i, type(token))
    elseif S.loose then
      word(S, token)
    elseif token == "--" then
      S.loose = true
    elseif token:sub(1, 2) == "--" then
      long_flag(S, token)
    elseif token:sub(1, 1) == "-" and #token > 1 then
      short_flag(S, token)
    else
      word(S, token)
    end
    S.i = S.i + 1
  end

  return { command = S.command, flags = S.flags, positionals = S.positionals }
end

return M
