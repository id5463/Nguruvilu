-- job_* 工具：给模型的通用后台作业入口（job_start / job_list / job_output / job_kill）。
--
-- delegate 的子代理也跑在 tools.jobs 上（notify=1），所以 job_list / job_output / job_kill
-- 也能管子代理的 job；子代理自己的清单看 delegate_list。

local M = {}

local text_util = require("text")

local function trim(text) return (tostring(text or ""):gsub("^%s+", ""):gsub("%s+$", "")) end

local function jobs()
  local found = package.loaded["tools.jobs"]
  if type(found) == "table" then return found end
  local ok, loaded = pcall(require, "tools.jobs")
  return ok and type(loaded) == "table" and loaded or nil
end

local function session_now()
  local scope = package.loaded["pack.scope"]
  if type(scope) == "table" and type(scope.session) == "function" then
    local ok, id = pcall(scope.session)
    if ok and type(id) == "string" and id ~= "" then return id end
  end
  local env = type(host.env) == "function" and host.env("NGU_SESSION") or nil
  return type(env) == "string" and env ~= "" and env or nil
end

function M.job_start(args)
  args = type(args) == "table" and args or {}
  local command = trim(args.command)
  if command == "" then return "要给 command（要跑的那条命令行）。" end
  local mod = jobs()
  if not mod then return "内核里没有 tools.jobs。" end
  local cwd = trim(args.cwd) ~= "" and trim(args.cwd) or nil
  local ok, made, err = pcall(mod.start, {
    command = command, cwd = cwd,
    notify = args.notify == true,
    session = session_now(),
  })
  if not ok then return "job_start 失败：" .. tostring(made) end
  if not made then return "起不来作业：" .. tostring(err) end
  local lines = {
    ("已起后台作业 %s"):format(made.id),
    ("日志：%s/jobs/%s.log"):format(tostring(host.home or "."), made.id),
    ("看输出：job_output { id = \"" .. made.id .. "\", wait_ms = 5000 }；清单：job_list；停：job_kill { id = \"" .. made.id .. "\" }"),
  }
  if args.notify == true then
    lines[#lines + 1] = "notify=1：跑完会自动回传（下一轮会收到【后台作业完成】）。"
  end
  return table.concat(lines, "\n")
end

function M.job_list()
  local mod = jobs()
  if not mod then return "内核里没有 tools.jobs。" end
  local ok, rows, err = pcall(mod.list)
  if not ok then return "job_list 失败：" .. tostring(rows) end
  if not rows then return "读不了作业目录：" .. tostring(err) end
  if #rows == 0 then return "没有后台作业。" end
  local lines = { ("后台作业 %d 个："):format(#rows) }
  for _, row in ipairs(rows) do
    local state
    if row.running then state = "running"
    elseif row.exit ~= nil then state = "exit " .. tostring(row.exit)
    else state = "ended" end
    lines[#lines + 1] = ("  %s  %-8s %s%s"):format(tostring(row.id), state,
      row.notify and "[notify] " or "", text_util.clip(trim(row.command), 90))
  end
  return table.concat(lines, "\n")
end

--- wait_ms 没给时的默认等待：`settings.job_wait_secs`（秒）→ 毫秒；没设或 ≤0 就是 0。
---
--- 为什么敢把它当默认（上一轮不敢）：那时 jobs.wait 对"不存在的作业 / 已死的 pid"
--- 会阻塞满预算 —— `job_output { id = "job-999", wait_ms = 60000 }` 真的卡 60 秒。
--- 现在 wait 第一圈就越过这些（.exit 已落盘、meta 不存在、pid 已不在、按了停止），
--- 已经结算的作业毫秒级返回，只有"真在跑"的作业才会等 —— 而这正是"读它的输出"时
--- 模型想要的：等到它结算，一次拿到完整答案，而不是轮询十几遍。
--- 预算本身和 `jobs.wait` 用的是同一个数（wait_cap_ms），一处改两处生效。
local function default_wait_ms(mod)
  if type(mod.wait_cap_ms) ~= "function" then return 0 end
  local ok, cap = pcall(mod.wait_cap_ms)
  if ok and type(cap) == "number" and cap > 0 then return math.floor(cap) end
  return 0
end

function M.job_output(args)
  args = type(args) == "table" and args or {}
  local id = trim(args.id)
  if id == "" then id = trim(args.job) end
  if id == "" then return "要给 id（job 号）。" end
  local mod = jobs()
  if not mod then return "内核里没有 tools.jobs。" end
  -- 没给 wait_ms 才用默认；显式给 0 就是"看一眼，不等"（模型轮询时不该被卡）。
  local wait_ms = tonumber(args.wait_ms)
  if wait_ms == nil then wait_ms = default_wait_ms(mod) end
  local waited = 0
  if wait_ms > 0 then
    local clock = host.now and host.now() or nil
    pcall(mod.wait, id, wait_ms)
    if clock and host.now then waited = math.max(0, host.now() - clock) end
  end
  local ok, out, err = pcall(mod.output, id, tonumber(args.tail) or 60)
  if not ok then return "job_output 失败：" .. tostring(out) end
  if not out then return tostring(err) end
  local code = type(mod.exit_of) == "function" and mod.exit_of(id) or nil
  local head = code ~= nil
    and ("作业 %s：已结束，退出码 %s"):format(id, tostring(code))
    or ("作业 %s：还在跑（还没有退出码）"):format(id)
  -- 等了多久要说出来：默认等（job_wait_secs）之后模型才知道"还没跑完"是等过了才说的，
  -- 以及下一把可以给 wait_ms = 0 只看一眼、别每次都等满。
  if wait_ms > 0 then
    local cap = default_wait_ms(mod)
    head = head .. ("（等了 %dms%s）"):format(
      math.floor(waited), waited >= wait_ms and "，到上限" or "")
    if cap > 0 then
      head = head .. ("；不等要给 wait_ms = 0；上限是 settings.job_wait_secs=%d 秒"):format(math.floor(cap / 1000))
    end
  end
  local body = tostring(out.text or "")
  if body == "" then return head .. "\n（还没有输出）" end
  return head .. "\n输出（末尾）：\n" .. body
end

function M.job_kill(args)
  args = type(args) == "table" and args or {}
  local id = trim(args.id)
  if id == "" then id = trim(args.job) end
  if id == "" then return "要给 id（job 号）。" end
  local mod = jobs()
  if not mod then return "内核里没有 tools.jobs。" end
  local ok, killed, err = pcall(mod.kill, id)
  if not ok then return "job_kill 失败：" .. tostring(killed) end
  if not killed then return tostring(err) end
  return ("已停 %s。"):format(id)
end

return M
