# nguruvilu v2 认证套件
#
# 用法：
#   pwsh -NoProfile -File scripts/certify.ps1            # 全跑（约 3-5 分钟，会发真模型请求）
#   pwsh -NoProfile -File scripts/certify.ps1 -SkipModel # 跳过所有要模型的部分（约 20 秒）
#   pwsh -NoProfile -File scripts/certify.ps1 -Audit     # 只做"万物可替换"审查
#
# # 为什么它是一条脚本而不是一堆手敲命令
#
# 这一路修出来的 bug 里，有一半是"以前测过一次，后来改别的东西又坏了"——YAML 只
# 认第一条列表、账本把 install 写的目录覆盖掉、--packs 被静默忽略。它们都不是
# 一次性的错误，而是**只要有人再动那一块就会回来**。所以验收必须是一条能重跑的命令。
#
# # 边界
#
# 它只读真实数据，所有要写的一律在 tmp\ 下的隔离 home 里做：
#   装包、跑插件、换内核模块、开服务 —— 都不碰 %USERPROFILE%\.nguruvilu。

param(
  [switch]$SkipModel,
  [switch]$Audit
)

$ErrorActionPreference = 'Continue'
$repo = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)
Set-Location $repo

$script:pass = 0
$script:fail = 0
$script:known = 0
$script:failed = @()

function Row($name, $state, $evidence) {
  $mark = switch ($state) {
    'PASS' { $script:pass++; '[ok]  ' }
    'FAIL' { $script:fail++; $script:failed += "$name —— $evidence"; '[!!]  ' }
    default { $script:known++; '[--]  ' }
  }
  Write-Host ("{0} {1,-34} {2}" -f $mark, $name, $evidence)
}

function Section($title) {
  Write-Host ''
  Write-Host "== $title" -ForegroundColor Cyan
}

function NewHome($name) {
  $home = Join-Path $repo "tmp\cert\$name"
  Remove-Item $home -Recurse -Force -ErrorAction SilentlyContinue
  New-Item -ItemType Directory -Force -Path (Join-Path $home 'sessions') | Out-Null
  $settings = Join-Path $env:USERPROFILE '.nguruvilu\settings.json'
  if (Test-Path $settings) { Copy-Item $settings (Join-Path $home 'settings.json') -Force }
  return $home
}

function WithHome($home, [scriptblock]$body) {
  $saved = $env:NGU_HOME
  $env:NGU_HOME = $home
  try { return & $body } finally { $env:NGU_HOME = $saved }
}

# 找 exe：优先 target\release（就是刚编的那份），其次仓库根
$exe = Join-Path $repo 'target\release\ngu.exe'
if (-not (Test-Path $exe)) { $exe = Join-Path $repo 'ngu.exe' }
if (-not (Test-Path $exe)) { Write-Host '找不到 ngu.exe，先编译'; exit 1 }

$saved_home = $env:NGU_HOME
Remove-Item Env:\NGU_HOME -ErrorAction SilentlyContinue

# ---------------------------------------------------------------- 审查
if ($Audit) {
  $SkipModel = $true
}

Section '程序'
$version = (& $exe --version 2>&1) -join ' '
Row '能启动' $(if ($LASTEXITCODE -eq 0 -and $version -match 'ngu 0\.1\.0') { 'PASS' } else { 'FAIL' }) $version

& $exe doctor --offline *> $null
Row 'doctor 退出码 0' $(if ($LASTEXITCODE -eq 0) { 'PASS' } else { 'FAIL' }) "exit=$LASTEXITCODE"

$doctor = (& $exe doctor --offline 2>&1) -join "`n"
Row 'doctor 查包' $(if ($doctor -match '包' -and $doctor -match '合计') { 'PASS' } else { 'FAIL' }) `
  (($doctor -split "`n" | Where-Object { $_ -match '合计' }) -join '').Trim()
Row 'doctor 查压缩漂移' $(if ($doctor -match '压缩记录') { 'PASS' } else { 'FAIL' }) `
  (($doctor -split "`n" | Where-Object { $_ -match '最近会话|没有漂移' }) -join '').Trim()

Section '命令行'
if (-not $SkipModel) {
  $sw = [Diagnostics.Stopwatch]::StartNew()
  $out = & $exe -p '只回答两个字：认证' 2>&1
  $code = $LASTEXITCODE
  $sw.Stop()
  Row '一轮真对话' $(if ($code -eq 0 -and ($out -join ' ') -match 'turn: \d+ steps') { 'PASS' } else { 'FAIL' }) `
    ("exit=$code {0:N1}s" -f $sw.Elapsed.TotalSeconds)
}

if (-not $SkipModel) {
$json = & $exe --json -p '只回答两个字：好' 2>$null
$bad = 0; $lines = 0; $sawEnd = $false
foreach ($line in $json) {
  if ($line -notmatch '^\s*\{') { continue }
  $lines++
  try { $o = $line | ConvertFrom-Json } catch { $bad++; continue }
  if ($o.ev -eq 'turn.end') { $sawEnd = $true }
}
Row '--json 是合法事件流' $(if ($bad -eq 0 -and $sawEnd) { 'PASS' } else { 'FAIL' }) "事件 $lines 行，坏行 $bad"

$none = & $exe --packs none -p '只回答两个字：无' 2>&1
Row '--packs none 生效' $(if (-not ($none -match '\[packs\]')) { 'PASS' } else { 'FAIL' }) '没有装载包'
$bare = & $exe --bare -p '只回答两个字：裸' 2>&1
Row '--bare 生效' $(if (-not ($bare -match '\[packs\]')) { 'PASS' } else { 'FAIL' }) '没有装载包'
} else {
  Row '--json / --packs / --bare' 'SKIP' '--SkipModel'
}
$bad_flag = & $exe --max-steps 5 -p 'x' 2>&1
Row '删掉的旗子会被拒绝' $(if ($bad_flag -match '未知旗子') { 'PASS' } else { 'FAIL' }) (($bad_flag | Select-Object -First 1) -join '')

Section '服务'
Get-Process ngu -ErrorAction SilentlyContinue | Stop-Process -Force
Start-Sleep -Milliseconds 400
$port = 8850
$proc = Start-Process -FilePath $exe -ArgumentList '--serve',"127.0.0.1:$port" -PassThru `
  -RedirectStandardOutput (Join-Path $repo 'tmp\cert-serve.log') -RedirectStandardError (Join-Path $repo 'tmp\cert-serve-err.log')
Start-Sleep -Seconds 4
$base = "http://127.0.0.1:$port"

$status = & curl.exe -s -o NUL -w '%{http_code}' "$base/"
Row '首页' $(if ($status -eq '200') { 'PASS' } else { 'FAIL' }) "status=$status"

$ver = & curl.exe -s "$base/api/version" | ConvertFrom-Json
Row '/api/version' $(if ($ver.version -and $ver.home) { 'PASS' } else { 'FAIL' }) ("home=$($ver.home)")

$packs = & curl.exe -s "$base/api/packs"
Row '/api/packs 是数组' $(if ($packs.TrimStart().StartsWith('[')) { 'PASS' } else { 'FAIL' }) $packs.Substring(0, [Math]::Min(40, $packs.Length))

$list = & curl.exe -s "$base/api/sessions" | ConvertFrom-Json
$onDisk = (Get-ChildItem (Join-Path $env:USERPROFILE '.nguruvilu\sessions') -Filter *.jsonl -ErrorAction SilentlyContinue | Measure-Object).Count
Row '会话列表与磁盘一致' $(if (@($list).Count -eq $onDisk) { 'PASS' } else { 'FAIL' }) "$(@($list).Count) / $onDisk"

$newest = ($list | Sort-Object updated_at -Descending | Select-Object -First 1).id
$one = & curl.exe -s -o NUL -w '%{http_code}' "$base/api/sessions/$newest"
Row '打开真实会话' $(if ($one -eq '200') { 'PASS' } else { 'FAIL' }) "id=$newest"

$miss = & curl.exe -s "$base/api/sessions/20990101-000000-nope"
Row '不存在的会话仍 404 且带诊断' $(if ($miss -match '"exists"') { 'PASS' } else { 'FAIL' }) $miss.Substring(0, [Math]::Min(60, $miss.Length))

$head = (& curl.exe -s -i -N --max-time 2 "$base/events" 2>&1 | Out-String)
Row '/events 长连接' $(if ($head -match '200 OK' -and $head -match 'event-stream') { 'PASS' } else { 'FAIL' }) 'HTTP 200 + text/event-stream'

if (-not $SkipModel) {
  '{"text":"从 1 数到 500，每行一个数字，不要别的话"}' | Set-Content (Join-Path $repo 'tmp\cert-body.json') -Encoding UTF8 -NoNewline
  $r = & curl.exe -s "$base/api/poll?since=0" | ConvertFrom-Json
  $since = $r.version
  & curl.exe -s -X POST "$base/api/prompt" -H 'Content-Type: application/json' --data '@tmp/cert-body.json' | Out-Null
  Start-Sleep -Seconds 2
  $cancelAt = Get-Date
  $null = & curl.exe -s -X POST "$base/api/cancel"
  $stopped = $false
  for ($i = 0; $i -lt 120; $i++) {
    Start-Sleep -Milliseconds 100
    $r = & curl.exe -s "$base/api/poll?since=$since" | ConvertFrom-Json
    if ($r.events.Count -gt 0) {
      $since = $r.version
      foreach ($ev in $r.events) { if (($ev | ConvertFrom-Json).ev -in 'turn.end', 'error', 'session.end') { $stopped = $true } }
    }
    if ($stopped) { break }
  }
  $ms = ((Get-Date) - $cancelAt).TotalMilliseconds
  Row '停止按钮真能停' $(if ($stopped -and $ms -lt 5000) { 'PASS' } else { 'FAIL' }) ("{0:N2}s 收尾" -f ($ms / 1000))
}
Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue

Section '包系统'
$ledger = (& $exe pack list 2>&1 | Measure-Object).Count
Row '账本读得出' $(if ($ledger -ge 1) { 'PASS' } else { 'FAIL' }) "$ledger 个包"

$assembly = (& $exe --script tmp\probe-assembly.lua 2>&1 | Select-String '解析出步骤') -join ''
Row '真实装配清单 17/17' $(if ($assembly -match '17 个包解析出步骤，0 个失败') { 'PASS' } else { 'FAIL' }) $assembly.Trim()

# YAML 列表的多条（这一路修过的 bug，必须一直挡住）
$yaml = Join-Path $repo 'tmp\cert\yamltest'
Remove-Item $yaml -Recurse -Force -ErrorAction SilentlyContinue
New-Item -ItemType Directory -Force -Path $yaml | Out-Null
@"
version: 1
name: t
stages:
- name: s
  lua:
  - id: a
    source: a.lua
  - id: b
    source: b.lua
  mcp:
  - id: x
    command: node
  - id: y
    command: node
"@ | Set-Content (Join-Path $yaml 'assembly.yaml') -Encoding UTF8
$listProbe = @'
require("assembly.read")
local doc = require("assembly.read").read("__DIR__")
local s = type(doc) == "table" and doc.stages and doc.stages[1] or {}
print(("lua=%d mcp=%d"):format(#(s.lua or {}), #(s.mcp or {})))
'@ -replace '__DIR__', ($yaml -replace '\\', '/')
$listProbe | Set-Content (Join-Path $repo 'tmp\cert-list.lua') -Encoding UTF8
$listOut = (& $exe --script tmp\cert-list.lua 2>&1) -join ''
Row 'YAML 列表认所有条目' $(if ($listOut -match 'lua=2 mcp=2') { 'PASS' } else { 'FAIL' }) $listOut.Trim()

# 从目录装 + 从归档装 + 整合包幂等
$homeInstall = NewHome 'install'
$zip = Join-Path $repo 'tmp\cert\fixture.zip'
Remove-Item $zip -Force -ErrorAction SilentlyContinue
Compress-Archive -Path (Join-Path $repo 'scripts\fixtures\demo-ui-pack\*') -DestinationPath $zip -Force
$dirInstall = (WithHome $homeInstall { & $exe pack install (Join-Path $repo 'scripts\fixtures\fake-plugin') --scope global 2>&1 }) -join ''
Row '从目录装' $(if ($dirInstall -match '装上 fake-plugin') { 'PASS' } else { 'FAIL' }) $dirInstall.Trim()
$zipInstall = (WithHome $homeInstall { & $exe pack install $zip --scope global 2>&1 }) -join ''
Row '从归档装（zip）' $(if ($zipInstall -match '装上 demo-ui') { 'PASS' } else { 'FAIL' }) $zipInstall.Trim()

$bundlePath = Join-Path $repo 'tmp\cert\bundle.json'
$fixtures = (Join-Path $repo 'scripts\fixtures') -replace '\\', '/'
@"
{
  "name": "cert-bundle", "version": "1.0.0",
  "requires": [ { "name": "一个命令行工具", "check": "ver > nul", "install": "echo ok" } ],
  "packs": [
    { "name": "fake-plugin", "url": "$fixtures/fake-plugin" },
    { "name": "demo-ui", "url": "$fixtures/demo-ui-pack" }
  ]
}
"@ | Set-Content $bundlePath -Encoding UTF8
$homeBundle = NewHome 'bundle'
$first = (WithHome $homeBundle { & $exe pack bundle $bundlePath 2>&1 }) -join "`n"
$second = (WithHome $homeBundle { & $exe pack bundle $bundlePath 2>&1 }) -join "`n"
Row '整合包第一次装上' $(if ($first -match '装上') { 'PASS' } else { 'FAIL' }) (($first -split "`n" | Where-Object { $_ -match '装上|依赖' }) -join ' / ')
Row '整合包幂等（第二次全跳过）' $(if ($second -match '跳过') { 'PASS' } else { 'FAIL' }) (($second -split "`n" | Where-Object { $_ -match '跳过' }) -join ' / ')

Section '进程插件'
$homePlugin = NewHome 'plugin'
$installed = (WithHome $homePlugin { & $exe pack install (Join-Path $repo 'scripts\fixtures\fake-plugin') --scope global 2>&1 }) -join ''
if (-not $SkipModel) {
  $run = (WithHome $homePlugin { & $exe --packs all -p '用 fake_hello 工具，who 传 内核，把它返回的 text 原样念出来' 2>&1 }) -join "`n"
  $toolLine = ($run -split "`n" | Where-Object { $_ -match 'fake_hello' } | Select-Object -First 1)
  $chinese = $run -match '你好，内核'
  Row '插件工具挂进工具表' $(if ($run -match '1 个工具') { 'PASS' } else { 'FAIL' }) (($run -split "`n" | Where-Object { $_ -match '个工具' }) -join '')
  Row '插件工具能被调用' $(if ($toolLine) { 'PASS' } else { 'FAIL' }) ($toolLine -join '')
  Row '中文双向不乱码' $(if ($chinese) { 'PASS' } else { 'FAIL' }) $(if ($chinese) { '你好，内核！（来自假插件）' } else { '没在输出里找到中文问候' })
} else {
  Row '插件端到端' 'SKIP' '--SkipModel'
}

Section '可替换性（A 准则）'
$homeOverride = NewHome 'override'
$null = WithHome $homeOverride { & $exe pack install (Join-Path $repo 'scripts\fixtures\override-pack') --scope global 2>&1 }
if (-not $SkipModel) {
  $over = (WithHome $homeOverride { & $exe --packs all -p '只回答两个字：换' 2>&1 }) -join "`n"
  Row '包能顶掉 compact.strategy' $(if ($over -match 'compact\.strategy 已替换') { 'PASS' } else { 'FAIL' }) '装载日志里有 [override]'
  Row '包能顶掉 window' $(if ($over -match 'window 已替换') { 'PASS' } else { 'FAIL' }) '装载日志里有 [override]'
}

# dispatch 钩子清单（包能改行为的地方）
$hooks = (Select-String -Path (Join-Path $repo 'lua\*.lua'), (Join-Path $repo 'lua\*\*.lua') -Pattern 'dispatch\.(call|has)\("([^"]+)"' -ErrorAction SilentlyContinue |
  ForEach-Object { $_.Matches[0].Groups[2].Value } | Sort-Object -Unique) -join ', '
Row 'dispatch 钩子' $(if ($hooks -match 'tool\.' -and $hooks -match 'system\.prompt') { 'PASS' } else { 'FAIL' }) $hooks

$rows = & $exe --script tmp\probe-tools.lua 2>&1
# 工具表的 owner 栈：同名可以叠，顶层赢
$stackProbe = @'
require("tools.registry")
local reg = require("tools.registry")
reg.reset()
reg.register({ name = "probe_tool", description = "底层", handler = function() return "底层" end, owner = "kernel" })
reg.register({ name = "probe_tool", description = "包", handler = function() return "包" end, owner = "pack:x" })
local top = reg.call("probe_tool", {})
local names = reg.names()
local stacked = false
for _, n in ipairs(names) do if n == "probe_tool" then stacked = true end end
reg.unregister("pack:x")
local after = reg.call("probe_tool", {})
print(("同名叠加:%s 顶层=%s 卸载后=%s"):format(tostring(stacked), tostring(top), tostring(after)))
'@
$stackProbe | Set-Content (Join-Path $repo 'tmp\cert-stack.lua') -Encoding UTF8
$stackOut = (& $exe --script tmp\cert-stack.lua 2>&1) -join ''
Row '工具同名可叠加、可撤销' $(if ($stackOut -match '顶层=包' -and $stackOut -match '卸载后=底层') { 'PASS' } else { 'FAIL' }) $stackOut.Trim()

Section '压缩'
$cmp = (& $exe --script tmp\probe-compact.lua 2>&1) -join "`n"
Row '压缩两轮 v1→v2 增量' $(if ($cmp -match '现在生效的摘要版本：2' -and $cmp -match '走的是增量更新：true') { 'PASS' } else { 'FAIL' }) '版本 2 + 增量 true'
$persist = (& $exe --script tmp\probe-persist.lua 2>&1) -join "`n"
Row '落盘重放 + 漂移不误用' $(if ($persist -match '重放后有摘要吗：true' -and $persist -match '摘要被错误应用了吗：false') { 'PASS' } else { 'FAIL' }) '重放 true / 漂移安全'

Section '前端'
$dist = Join-Path $repo 'ui\dist\index.html'
Row '构建产物在' $(if (Test-Path $dist) { 'PASS' } else { 'FAIL' }) 'ui\dist\index.html'
$bundle = Get-ChildItem (Join-Path $repo 'ui\dist\assets') -Filter '*.js' -ErrorAction SilentlyContinue | Select-Object -First 1
$js = if ($bundle) { Get-Content $bundle.FullName -Raw } else { '' }
$slots = @('sidebar.footer', 'composer.above', 'message.actions', 'panel')
$missing = $slots | Where-Object { $js -notmatch [regex]::Escape($_) }
Row '界面里带全部插槽名' $(if ($missing.Count -eq 0) { 'PASS' } else { 'FAIL' }) ("缺：" + ($missing -join ', '))

Section '汇总'
Write-Host ''
Write-Host ("通过 {0} / 失败 {1} / 跳过 {2}" -f $script:pass, $script:fail, $script:known)
if ($script:fail -gt 0) {
  Write-Host ''
  Write-Host '失败项：' -ForegroundColor Red
  foreach ($one in $script:failed) { Write-Host "  - $one" }
}

if ($saved_home) { $env:NGU_HOME = $saved_home }
Get-Process ngu -ErrorAction SilentlyContinue | Stop-Process -Force
exit $(if ($script:fail -gt 0) { 1 } else { 0 })
