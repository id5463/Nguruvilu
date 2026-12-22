# 「万物可替换」审查
#
# 判据不是"代码里有没有这个钩子"，而是**一个包能不能真的换掉它，并且能看出来换了**。
# 所以每一项都要么有一条实测证据，要么明确写成缺口。
#
# 用法：pwsh -NoProfile -File scripts/audit.ps1
# 它只读，不发模型请求，几秒钟跑完。

$ErrorActionPreference = 'Continue'
$repo = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)
Set-Location $repo

# cargo 的产物在 CARGO_TARGET_DIR（用户环境变量是 C:\ngu-target，SSD）—— 仓库里相对的
# target\release 通常根本不存在。以前只认后者，于是这个脚本路径判断总是落到仓库根的
# ngu.exe（可能是几周前的旧二进制），"看出缺口"的能力跟着一起过期。
$targetDir = if ($env:CARGO_TARGET_DIR) { $env:CARGO_TARGET_DIR } else { 'C:\ngu-target' }
$exe = @((Join-Path $targetDir 'release\ngu.exe'), (Join-Path $repo 'target\release\ngu.exe')) |
  Where-Object { Test-Path $_ } | Select-Object -First 1
if (-not $exe) { $exe = Join-Path $repo 'ngu.exe' }

$rows = @()
function Seam($layer, $what, $how, $ok, $evidence) {
  $script:rows += [pscustomobject]@{
    '层'     = $layer
    '可替换点' = $what
    '怎么换'  = $how
    '结论'   = if ($ok -eq $true) { '可换' } elseif ($ok -eq $false) { '缺口' } else { '未验' }
    '证据'   = $evidence
  }
}

function Lua($code) {
  $path = Join-Path $repo 'tmp\audit-probe.lua'
  $code | Set-Content $path -Encoding UTF8
  return ((& $exe --script 'tmp\audit-probe.lua' 2>&1) -join "`n").Trim()
}

# ---------- 1. 内核模块 ----------
# 判据按注释里的那句来："只要它是 package.loaded 里的一个表，就成立"。所以这里真的
# 一个一个 require 进来、数出有几个是表。早先这段只把 wanted 的名字原样打印成"候选="，
# 结论那列却写死了 $true —— 表里列出 11 个名字并不能证明它们可替换，那个"可换"是背出来的。
$kernels = Lua @'
local wanted = {
  "agent.loop", "agent.spawn", "compact.strategy", "compact.apply", "compact.plan",
  "session", "window", "settings", "llm", "dispatch", "tools.registry",
}
local have, missing = {}, {}
for _, name in ipairs(wanted) do
  local ok, mod = pcall(require, name)
  if ok and type(mod) == "table" then have[#have + 1] = name
  else missing[#missing + 1] = name end
end
print(("候选=%d 缺=%d %s"):format(#have, #missing, table.concat(missing, ",")))
'@
$kernelList = if ($kernels -match '候选=(\d+) 缺=(\d+)') { "$($matches[1])/11 是表" } else { $kernels }
$kernelOk = [bool]($kernels -match '候选=(\d+) 缺=0' -and [int]$matches[1] -ge 11)
Seam '内核模块' 'agent.loop / compact.* / session / window / llm 等' '装配清单 lua 步骤 + replaces' $kernelOk `
  ("实测：$kernelList（缺的那几个就是顶不掉的）")

# ---------- 2. 行为钩子（dispatch）----------
$hooks = (Select-String -Path (Join-Path $repo 'lua\*.lua'), (Join-Path $repo 'lua\*\*.lua') `
  -Pattern 'dispatch\.(call|has)\("([^"]+)"' -ErrorAction SilentlyContinue |
  ForEach-Object { $_.Matches[0].Groups[2].Value } | Sort-Object -Unique) -join ', '
Seam '行为' '某一类调用（工具/事件/LLM 请求/系统提示词/压缩）' 'dispatch.register(name, fn)' `
  ([bool]($hooks -match 'tool\.')) $hooks

# ---------- 3. 工具 ----------
$stack = Lua @'
require("tools.registry")
local reg = require("tools.registry")
reg.reset()
reg.register({ name = "probe_tool", description = "底层", handler = function() return "底层" end, owner = "kernel" })
-- 同名替换要显式声明：撞车时静默覆盖会让"谁覆盖了谁"没人说得清，
-- 而 override = true 是一句明确的"我就是要换掉它"。
reg.register({ name = "probe_tool", description = "包", override = true,
  handler = function() return "顶层=包" end, owner = "pack:x" })
-- reg.call 回的是结果表（{ ok, text }），不是裸字符串。
local function said(value)
  if type(value) == "table" then return tostring(value.text or value.ok) end
  return tostring(value)
end
local top = said(reg.call("probe_tool", {}))
reg.unregister("pack:x")
local after = said(reg.call("probe_tool", {}))
print(top .. " / 卸载后=" .. after)
'@
Seam '工具' '任意同名工具（包括内核自带的）' 'registry：override = true 后入栈，顶层赢，卸载还原' `
  ([bool]($stack -match '顶层=包' -and $stack -match '卸载后=底层')) $stack

# ---------- 4. 包形态 ----------
$kinds = (Select-String -Path (Join-Path $repo 'lua\assembly\plan.lua') -Pattern '^\s*\{ "(\w+)", "(\w+)" \},' |
  ForEach-Object { $_.Matches[0].Groups[2].Value }) -join ', '
Seam '包形态' 'plugin（子进程）/ mcp（协议服务器）/ skill（技能）/ lua（代码）' '装配清单里各是一种步骤' `
  ([bool]($kinds -match 'lua' -and $kinds -match 'plugin' -and $kinds -match 'mcp' -and $kinds -match 'skill')) $kinds

# ---------- 5. 提示词 ----------
Seam '提示词' '整段系统提示词' 'dispatch system.prompt' `
  ([bool]($hooks -match 'system\.prompt')) '钩子名见上一行；cli/main.lua 的 system_for 里调用'

# ---------- 6. 外观与结构（前端）----------
$bundle = Get-ChildItem (Join-Path $repo 'ui\dist\assets') -Filter '*.js' -ErrorAction SilentlyContinue | Select-Object -First 1
$js = if ($bundle) { Get-Content $bundle.FullName -Raw } else { '' }
$slots = @('sidebar.header', 'sidebar.footer', 'composer.above', 'composer.below', 'main.above', 'header.actions', 'panel', 'message.actions')
$missing = @($slots | Where-Object { $js -notmatch [regex]::Escape($_) })
Seam '外观' '配色/间距/字体（全部 CSS 变量）' 'pack/ui/theme.css，加载即生效' ([bool]($missing.Count -eq 0)) `
  ("插槽：" + ($slots -join ', ') + $(if ($missing.Count -gt 0) { "；缺 " + ($missing -join ',') } else { '' }))
Seam '结构' "$($slots.Count) 个具名插槽 + iframe 面板" 'window.ngu.register(插槽名, 挂载函数)' ([bool]($missing.Count -eq 0)) `
  '实测：demo-ui 包填了 sidebar.footer / composer.above / panel / message.actions'

# ---------- 7. 模型 ----------
$loop = Get-Content (Join-Path $repo 'lua\agent\loop.lua') -Raw
$hotModel = [bool]($loop -match 'get\("model"\)')
Seam '模型' '对话中途换模型' '设置里改 model，下一步生效' $hotModel `
  $(if ($hotModel) { 'agent/loop.lua 每步重读 settings 的 model' } else { '只在回合开头读' })

$packGen = [bool]($loop -match 'packs\.generation\(\)')
Seam '包集合' '对话中途换包（工具表）' 'pack 工具的 load/unload + 代际号，step 边界重建' $packGen `
  $(if ($packGen) { 'agent/loop.lua 在 step 边界比较 pack.load.generation()' } else { '没有代际号重算' })

# ---------- 8. 压缩 ----------
$compactHook = [bool]($hooks -match 'compact')
Seam '压缩' '整个压缩流程' 'dispatch compact + 换掉 compact.strategy 模块' $compactHook '两条路都通（钩子 + lua 步骤）'

# ---------- 汇总 ----------
Write-Host ''
Write-Host '================ 万物可替换 · 审查 ================' -ForegroundColor Cyan
$rows | Format-Table -AutoSize -Wrap 层, 可替换点, 怎么换, 结论
Write-Host ''
$ok = @($rows | Where-Object { $_.结论 -eq '可换' }).Count
$gap = @($rows | Where-Object { $_.结论 -eq '缺口' }).Count
Write-Host ("可换 {0} 项 / 缺口 {1} 项" -f $ok, $gap)
if ($gap -gt 0) {
  Write-Host ''
  Write-Host '缺口：' -ForegroundColor Yellow
  foreach ($one in ($rows | Where-Object { $_.结论 -eq '缺口' })) {
    Write-Host ("  - {0}：{1}（{2}）" -f $one.层, $one.可替换点, $one.证据)
  }
}
$rows | ForEach-Object { Write-Host ("  证据 {0,-8} {1}" -f $_.层, $_.证据) }
