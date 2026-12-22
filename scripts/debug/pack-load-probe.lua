-- 包系统装载探针：把 pack.load 需要的兄弟模块装好，按账本装载包，打印 报告 + override marker + 插件工具是否可用。
-- 用法：NGU_HOME=<临时 home> ngu --script scripts/debug/pack-load-probe.lua [PROBE_SESSION=<会话id>]
-- 把 pack.load 需要的兄弟模块先加载进 package.loaded（正常流程由 init.lua 装好）
-- （上面三行原来把 "\n" 写成了字面量，注释读成一行 —— 现在各占一行。）
for _, mod in ipairs({ "pack.scope", "pack.ledger", "pack.content", "pack.install", "pack.uninstall", "pack.manifest",
  "settings", "state", "mcp.client", "mcp.tools", "plugin.protocol", "plugin.register",
  "assembly.read", "assembly.plan", "loader.apply", "tools.registry", "tools.builtin" }) do
  local ok, err = pcall(require, mod)
  if not ok then print("REQUIRE-FAIL " .. mod .. ": " .. tostring(err)) end
end
local settings_mod = package.loaded["settings"]
if type(settings_mod) == "table" and type(settings_mod.load) == "function" then pcall(settings_mod.load, host.home) end
local registry = require("tools.registry")
if registry.reset then registry.reset() end
for _, def in ipairs(require("tools.builtin").all()) do registry.register(def) end
local load = require("pack.load")
local session = type(host.env) == "function" and host.env("PROBE_SESSION") or nil
if session == "" then session = nil end
local report = load.load({ registry = registry, session = session })
for _, line in ipairs(load.summary(report)) do print("SUMMARY " .. tostring(line)) end
print("packs=" .. table.concat(report.packs or {}, ","))
print("mcp=" .. table.concat(report.mcp or {}, ","))
print("tools=" .. tostring(report.tools))
local has = false
for _, n in ipairs(registry.names()) do if n == "fake_hello" then has = true end end
print("has_fake_hello=" .. tostring(has) .. " session=" .. tostring(session))
local strat = package.loaded["compact.strategy"]
print("strategy_marker=" .. tostring(type(strat) == "table" and strat.marker or "(nil)"))
local win = package.loaded["window"]
print("window_marker=" .. tostring(type(win) == "table" and win.marker or "(nil)"))
if has then
  local ok, res = pcall(registry.call, "fake_hello", { who = "包测试" })
  local text = ok and (type(res) == "table" and (res.text or res.message or tostring(res)) or tostring(res)) or tostring(res)
  print("call_fake_hello ok=" .. tostring(ok) .. " -> " .. tostring(text))
end



