# nguruvilu v2 分节认证
#
# # 为什么按"节"跑，而不是一条大套件
#
# 一条大套件的失败方式很坏：八件事串成一条，任何一件卡住，整条就没有输出，
# 而你看不出卡在哪。所以这里一次只跑一节：
#
#   pwsh -NoProfile -File scripts/certify.ps1 -Only 程序        # 两三秒
#   pwsh -NoProfile -File scripts/certify.ps1 -Only 服务        # 十几秒（起一个服务）
#   pwsh -NoProfile -File scripts/certify.ps1 -Only 替换,前端   # 几秒
#   pwsh -NoProfile -File scripts/certify.ps1                   # 逐节跑，每节都报耗时
#
# 而且**每条外部命令都有硬超时**。超过就是那条命令有病，不再等它：
# 一个检查超过一分钟跑不完，说明程序本身坏了，不该让等的人来承担。

param(
  [string]$Only = 'all',
  [switch]$SkipModel,
  [int]$CmdTimeout = 30
)

$ErrorActionPreference = 'Continue'
$repo = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)
Set-Location $repo

$script:pass = 0
$script:fail = 0
$script:skip = 0
$script:failed = @()

# 用**仓库根**那份 exe，不是 release 目录里的。
#
# 界面目录是相对 exe 解析的：从 release 目录起服务，它会去找 <exe 旁>/ui\dist
# —— 那不存在，首页就是 404，而 error 里只会说 404。
# 所以先把刚编好的二进制同步到仓库根，再统一用它。
#
# release 目录在哪要看 CARGO_TARGET_DIR：用户环境变量里设的是 C:\ngu-target（SSD），
# 仓库里那个相对的 target\release 通常**根本不存在** —— 早先只认它，于是"同步刚编好的
# 二进制"这一步一直静默地什么也没做。
$targetDir = if ($env:CARGO_TARGET_DIR) { $env:CARGO_TARGET_DIR } else { 'C:\ngu-target' }
$exe = Join-Path $repo 'ngu.exe'
$built = @((Join-Path $targetDir 'release\ngu.exe'), (Join-Path $repo 'target\release\ngu.exe')) |
  Where-Object { Test-Path $_ } | Select-Object -First 1
if ($built) {
  $copy = $true
  if (Test-Path $exe) {
    $copy = (Get-Item $built).LastWriteTime -gt (Get-Item $exe).LastWriteTime
  }
  if ($copy) { Copy-Item $built $exe -Force }
}
if (-not (Test-Path $exe)) { $exe = $built }
if (-not $exe) { throw "找不到 ngu.exe（找过仓库根和 $targetDir\release）" }

# ---------------------------------------------------------------- 小工具

function Row($name, $state, $evidence) {
  $mark = switch ($state) {
    'PASS' { $script:pass++; '[ok]  ' }
    'FAIL' { $script:fail++; $script:failed += "$name —— $evidence"; '[!!]  ' }
    default { $script:skip++; '[--]  ' }
  }
  Write-Host ("{0} {1,-32} {2}" -f $mark, $name, $evidence)
}

# 外部命令：带硬超时。
#
# `timedOut` 必须和"失败"分开 —— 超时说的事是"它卡住了"，和"它跑了但结果不对"
# 完全是两类问题，混在一起就没法查。
function Cmd([string]$file, [string[]]$arguments, [int]$timeout = $CmdTimeout) {
  $outFile = Join-Path $repo 'tmp\cert-cmd.out'
  $errFile = Join-Path $repo 'tmp\cert-cmd.err'
  Remove-Item $outFile, $errFile -Force -ErrorAction SilentlyContinue
  # 参数里有空格时必须自己加引号：Start-Process 是把 -ArgumentList 拼成一整行
  # 交给 CreateProcess 的，不会替你转义。实测后果：一句带空格的 prompt 被拆成
  # 好几个参数，CLI 把其中一个当成子命令，报"未知子命令"。
  $line = ($arguments | ForEach-Object {
    $one = [string]$_
    if ($one -match '[\s"]') { '"' + ($one -replace '"', '\"') + '"' } else { $one }
  }) -join ' '
  $proc = Start-Process -FilePath $file -ArgumentList $line -PassThru -WindowStyle Hidden `
    -RedirectStandardOutput $outFile -RedirectStandardError $errFile -ErrorAction SilentlyContinue
  if (-not $proc) { return [pscustomobject]@{ out = ''; code = -1; timedOut = $false } }
  $done = $proc.WaitForExit($timeout * 1000)
  if (-not $done) {
    try { $proc.Kill($true) } catch { }
    return [pscustomobject]@{ out = ''; code = -2; timedOut = $true }
  }
  $out = (Get-Content $outFile -Raw -ErrorAction SilentlyContinue) + (Get-Content $errFile -Raw -ErrorAction SilentlyContinue)
  return [pscustomobject]@{ out = ($out -replace "`r", '').Trim(); code = $proc.ExitCode; timedOut = $false }
}

function Ngu([string[]]$arguments, [int]$timeout = $CmdTimeout) {
  return (Cmd $exe $arguments $timeout)
}

function NewHome($name) {
  $workHome = Join-Path $repo "tmp\cert\$name"
  # 只准删 tmp 底下的东西。
  #
  # 这不是洁癖：这一路真的发生过一次"真实 home 的状态目录被整个删掉"，
  # 而目录级删除在 PowerShell 里只差一个变量算错。给递归删除加一条路径断言，
  # 代价是一行，换来的是"就算变量算错也删不到用户数据"。
  if ($workHome -notmatch '[\\/]tmp[\\/]') { throw "拒绝删除 $workHome：不在 tmp 下面" }
  Remove-Item $workHome -Recurse -Force -ErrorAction SilentlyContinue
  New-Item -ItemType Directory -Force -Path (Join-Path $workHome 'sessions') | Out-Null
  $settings = Join-Path $env:USERPROFILE '.nguruvilu\settings.json'
  if (Test-Path $settings) { Copy-Item $settings (Join-Path $workHome 'settings.json') -Force }
  return $workHome
}

function WithHome($workHome, [scriptblock]$body) {
  $saved = $env:NGU_HOME
  $env:NGU_HOME = $workHome
  try { return & $body } finally { $env:NGU_HOME = $saved }
}

function Probe([string]$code) {
  $path = Join-Path $repo 'tmp\cert-probe.lua'
  [IO.File]::WriteAllText($path, $code, (New-Object Text.UTF8Encoding($false)))
  return (Ngu @('--script', 'tmp\cert-probe.lua'))
}

# 写探针用的 YAML/JSON：**不带 BOM**。
#
# `Set-Content -Encoding UTF8` 在 PS 5.1 里写 BOM（EF BB BF），pwsh 7 里不写 ——
# 同一个脚本在两个 shell 下跑出的文件字节不同，于是"认证"的结果跟着不同：
#   * assembly.yaml 带 BOM 时 `assembly.read` 认不出首行的 `stages:`，
#     报"这一行既不是 key: value 也不是 - item"（实测 5.1 = READ ERROR，7 = lua=2 mcp=2）。
#   * bundle.json 带 BOM 时 `host.json_decode` 直接解不开（实测 with_bom=false）。
# 这两个解析器都是仓库自己的代码（不在我这次的改动范围里），所以不指望它们去 BOM；
# 认证脚本自己写出去的东西就该是两边一致的字节。这里沿用上面 Probe 已经用过的那条
# `UTF8Encoding($false)` 写法 —— 同一件事在同一个文件里不该有两种做法。
function Write-Utf8NoBom([string]$path, [string]$text) {
  [IO.File]::WriteAllText($path, $text, (New-Object Text.UTF8Encoding($false)))
}

# ---------------------------------------------------------------- 各节

function Section-程序 {
  $v = Ngu @('--version') 10
  Row '能启动' $(if ($v.code -eq 0 -and $v.out -match 'ngu 0\.1\.0') { 'PASS' } else { 'FAIL' }) $v.out

  $d = Ngu @('doctor', '--offline') 25
  Row 'doctor 退出码 0' $(if ($d.code -eq 0) { 'PASS' } else { 'FAIL' }) "exit=$($d.code)$(if($d.timedOut){' 超时'})"
  $packLine = (($d.out -split "`n") | Where-Object { $_ -match '合计' }) -join ''
  Row 'doctor 查包' $(if ($d.out -match '合计') { 'PASS' } else { 'FAIL' }) $packLine.Trim()
  $driftLine = (($d.out -split "`n") | Where-Object { $_ -match '最近会话|漂移' }) -join ''
  Row 'doctor 查压缩漂移' $(if ($d.out -match '压缩记录') { 'PASS' } else { 'FAIL' }) $driftLine.Trim()
}

function Section-命令行 {
  if ($SkipModel) { Row '命令行（要模型）' 'SKIP' '-SkipModel'; return }

  $sw = [Diagnostics.Stopwatch]::StartNew()
  $r = Ngu @('-p', '只回答两个字：认证') 120
  $sw.Stop()
  Row '一轮真对话' $(if (-not $r.timedOut -and $r.out -match 'turn: \d+ steps') { 'PASS' } else { 'FAIL' }) `
    ("{0:N1}s {1}" -f $sw.Elapsed.TotalSeconds, $(if ($r.timedOut) { '超时' } else { '' }))

  $none = (WithHome (NewHome 'packsnone') { Ngu @('--packs', 'none', '-p', '只回答两个字：无') 120 })
  Row '--packs none 生效' $(if (-not ($none.out -match '\[packs\]')) { 'PASS' } else { 'FAIL' }) '没有装载包'
  $bare = (WithHome (NewHome 'bare') { Ngu @('--bare', '-p', '只回答两个字：裸') 120 })
  Row '--bare 生效' $(if (-not ($bare.out -match '\[packs\]')) { 'PASS' } else { 'FAIL' }) '没有装载包'

  $bad = Ngu @('--max-steps', '5', '-p', 'x') 10
  Row '删掉的旗子会被拒绝' $(if ($bad.out -match '未知旗子') { 'PASS' } else { 'FAIL' }) (($bad.out -split "`n")[0])
}

function Section-服务 {
  # **不杀别的 ngu 进程**：这里是"这台机器上所有 ngu.exe"（用户开着的窗口、别的对话进程、
  # 服务器入口）—— 全局 Stop-Process 会把它掐断（AGENTS 硬规矩 2："不杀正在跑的进程"）。
  # 早先这里确实是 `Get-Process ngu | Stop-Process -Force`，目的只是为了腾出 8860 端口。
  # 现在改成"先看端口，被占就说清楚并跳过这一节"，只在本节末尾杀自己起的那一个。
  $port = 8860
  $busy = $false
  try {
    $busy = [bool](Get-NetTCPConnection -LocalPort $port -State Listen -ErrorAction Stop)
  } catch {
    # 拿不到 Get-NetTCPConnection（老系统/权限）就自己试一下：连得上就是被占了。
    try {
      $probe = Cmd 'curl.exe' @('-s', '-o', 'NUL', '--max-time', '1', "http://127.0.0.1:$port/") 3
      $busy = ($probe.out -ne '')
    } catch { $busy = $false }
  }
  if ($busy) {
    Row '服务起得来' 'SKIP' "port=$port 已被占用 —— 不杀别人，换一个空端口再来（或先关掉占用它的进程）"
    return
  }
  $proc = Start-Process -FilePath $exe -ArgumentList '--serve', "127.0.0.1:$port" -PassThru -WindowStyle Hidden `
    -RedirectStandardOutput (Join-Path $repo 'tmp\cert-serve.log') -RedirectStandardError (Join-Path $repo 'tmp\cert-serve-err.log')
  $base = "http://127.0.0.1:$port"

  # 等端口起来，最多 10 秒；等不到就说明它没起来，不必再等
  $up = $false
  for ($i = 0; $i -lt 40; $i++) {
    Start-Sleep -Milliseconds 250
    $probe = Cmd 'curl.exe' @('-s', '-o', 'NUL', '-w', '%{http_code}', '--max-time', '2', "$base/") 5
    if ($probe.out -eq '200') { $up = $true; break }
  }
  Row '服务起得来' $(if ($up) { 'PASS' } else { 'FAIL' }) "port=$port"
  if (-not $up) { Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue; return }

  $ver = Cmd 'curl.exe' @('-s', '--max-time', '5', "$base/api/version") 8
  Row '/api/version' $(if ($ver.out -match '"home"') { 'PASS' } else { 'FAIL' }) $ver.out.Substring(0, [Math]::Min(50, $ver.out.Length))

  $packs = Cmd 'curl.exe' @('-s', '--max-time', '5', "$base/api/packs") 8
  Row '/api/packs 是数组' $(if ($packs.out.TrimStart().StartsWith('[')) { 'PASS' } else { 'FAIL' }) $packs.out.Substring(0, [Math]::Min(30, $packs.out.Length))

  $sessions = Cmd 'curl.exe' @('-s', '--max-time', '10', "$base/api/sessions") 15
  $count = 0; $newest = $null
  try { $parsed = $sessions.out | ConvertFrom-Json; $count = @($parsed).Count; $newest = ($parsed | Sort-Object updated_at -Descending | Select-Object -First 1).id } catch { }
  $onDisk = (Get-ChildItem (Join-Path $env:USERPROFILE '.nguruvilu\sessions') -Filter *.jsonl -ErrorAction SilentlyContinue | Measure-Object).Count
  Row '会话列表与磁盘一致' $(if ($count -eq $onDisk -and $count -gt 0) { 'PASS' } else { 'FAIL' }) "$count / $onDisk"

  if ($newest) {
    $one = Cmd 'curl.exe' @('-s', '-o', 'NUL', '-w', '%{http_code}', '--max-time', '10', "$base/api/sessions/$newest") 15
    Row '打开真实会话' $(if ($one.out -eq '200') { 'PASS' } else { 'FAIL' }) "id=$newest"
  }

  $miss = Cmd 'curl.exe' @('-s', '--max-time', '5', "$base/api/sessions/20990101-000000-nope") 8
  Row '不存在的会话带诊断' $(if ($miss.out -match '"exists"') { 'PASS' } else { 'FAIL' }) $miss.out.Substring(0, [Math]::Min(50, $miss.out.Length))

  $head = Cmd 'curl.exe' @('-s', '-i', '-N', '--max-time', '2', "$base/events") 8
  Row '/events 长连接' $(if ($head.out -match '200 OK' -and $head.out -match 'event-stream') { 'PASS' } else { 'FAIL' }) 'HTTP 200 + text/event-stream'

  Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue
}

function Section-包 {
  $list = Ngu @('pack', 'list') 15
  $n = @($list.out -split "`n" | Where-Object { $_ -match '@' }).Count
  Row '账本读得出' $(if ($n -ge 1) { 'PASS' } else { 'FAIL' }) "$n 个包"

  $asm = Ngu @('--script', 'tmp\probe-assembly.lua') 25
  $line = (($asm.out -split "`n") | Where-Object { $_ -match '解析出步骤' }) -join ''
  Row '真实装配清单全部可解析' $(if ($line -match '，0 个失败') { 'PASS' } else { 'FAIL' }) $line.Trim()

  $yaml = Join-Path $repo 'tmp\cert\yamltest'
  Remove-Item $yaml -Recurse -Force -ErrorAction SilentlyContinue
  New-Item -ItemType Directory -Force -Path $yaml | Out-Null
  $yamlDoc = @"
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
"@
  Write-Utf8NoBom (Join-Path $yaml 'assembly.yaml') $yamlDoc
  $probe = @'
require("assembly.read")
local doc = require("assembly.read").read("__DIR__")
local s = type(doc) == "table" and doc.stages and doc.stages[1] or {}
print(("lua=%d mcp=%d"):format(#(s.lua or {}), #(s.mcp or {})))
'@ -replace '__DIR__', ($yaml -replace '\\', '/')
  $out = Probe $probe
  Row 'YAML 列表认所有条目' $(if ($out.out -match 'lua=2 mcp=2') { 'PASS' } else { 'FAIL' }) $out.out

  $workHome = NewHome 'install'
  $fromDir = (WithHome $workHome { Ngu @('pack', 'install', (Join-Path $repo 'scripts\fixtures\fake-plugin'), '--scope', 'global') 30 })
  Row '从目录装' $(if ($fromDir.out -match '装上 fake-plugin') { 'PASS' } else { 'FAIL' }) $fromDir.out

  $zip = Join-Path $repo 'tmp\cert\fixture.zip'
  Remove-Item $zip -Force -ErrorAction SilentlyContinue
  Compress-Archive -Path (Join-Path $repo 'scripts\fixtures\demo-ui-pack\*') -DestinationPath $zip -Force
  $fromZip = (WithHome $workHome { Ngu @('pack', 'install', $zip, '--scope', 'global') 30 })
  Row '从归档装（zip）' $(if ($fromZip.out -match '装上 demo-ui') { 'PASS' } else { 'FAIL' }) $fromZip.out

  $bundlePath = Join-Path $repo 'tmp\cert\bundle.json'
  $fixtures = (Join-Path $repo 'scripts\fixtures') -replace '\\', '/'
  $bundleDoc = @"
{
  "name": "cert-bundle", "version": "1.0.0",
  "requires": [ { "name": "一个命令行工具", "check": "ver > nul", "install": "echo ok" } ],
  "packs": [
    { "name": "fake-plugin", "url": "$fixtures/fake-plugin" },
    { "name": "demo-ui", "url": "$fixtures/demo-ui-pack" }
  ]
}
"@
  Write-Utf8NoBom $bundlePath $bundleDoc
  $bhome = NewHome 'bundle'
  $first = (WithHome $bhome { Ngu @('pack', 'bundle', $bundlePath) 40 })
  $second = (WithHome $bhome { Ngu @('pack', 'bundle', $bundlePath) 40 })
  Row '整合包第一次装上' $(if ($first.out -match '装上') { 'PASS' } else { 'FAIL' }) (($first.out -split "`n" | Where-Object { $_ -match '装上|依赖' }) -join ' / ')
  Row '整合包幂等' $(if ($second.out -match '跳过') { 'PASS' } else { 'FAIL' }) (($second.out -split "`n" | Where-Object { $_ -match '跳过' }) -join ' / ')
}

function Section-插件 {
  if ($SkipModel) { Row '插件端到端（要模型）' 'SKIP' '-SkipModel'; return }
  $workHome = NewHome 'plugin'
  $null = WithHome $workHome { Ngu @('pack', 'install', (Join-Path $repo 'scripts\fixtures\fake-plugin'), '--scope', 'global') 30 }
  $run = (WithHome $workHome { Ngu @('--packs', 'all', '-p', '用 fake_hello 工具，who 传 内核，把它返回的 text 原样念出来') 120 })
  if ($run.timedOut) { Row '插件端到端' 'FAIL' '超过 120 秒 —— 这条路卡住了'; return }
  Row '插件工具挂进工具表' $(if ($run.out -match '1 个工具') { 'PASS' } else { 'FAIL' }) (($run.out -split "`n" | Where-Object { $_ -match '个工具' }) -join '')
  Row '插件工具能被调用' $(if ($run.out -match 'fake_hello') { 'PASS' } else { 'FAIL' }) (($run.out -split "`n" | Where-Object { $_ -match 'fake_hello' } | Select-Object -First 1) -join '')
  Row '中文双向不乱码' $(if ($run.out -match '你好，内核') { 'PASS' } else { 'FAIL' }) $(if ($run.out -match '你好，内核') { '你好，内核！（来自假插件）' } else { '没找到中文问候' })
}

function Section-替换 {
  if ($SkipModel) { Row '内核模块替换（要模型）' 'SKIP' '-SkipModel'; return }
  $workHome = NewHome 'override'
  $null = WithHome $workHome { Ngu @('pack', 'install', (Join-Path $repo 'scripts\fixtures\override-pack'), '--scope', 'global') 30 }
  $run = (WithHome $workHome { Ngu @('--packs', 'all', '-p', '只回答两个字：换') 120 })
  Row '包能顶掉 compact.strategy' $(if ($run.out -match 'compact\.strategy 已替换') { 'PASS' } else { 'FAIL' }) '装载日志里有 [override]'
  Row '包能顶掉 window' $(if ($run.out -match 'window 已替换') { 'PASS' } else { 'FAIL' }) '装载日志里有 [override]'
}

function Section-压缩 {
  $cmp = Ngu @('--script', 'tmp\probe-compact.lua') 30
  Row '两轮 v1→v2 增量' $(if ($cmp.out -match '现在生效的摘要版本：2' -and $cmp.out -match '走的是增量更新：true') { 'PASS' } else { 'FAIL' }) '版本 2 + 增量 true'
  $pst = Ngu @('--script', 'tmp\probe-persist.lua') 30
  Row '落盘重放 + 漂移安全' $(if ($pst.out -match '重放后有摘要吗：true' -and $pst.out -match '摘要被错误应用了吗：false') { 'PASS' } else { 'FAIL' }) '重放 true / 漂移安全'
}

function Section-前端 {
  Row '构建产物在' $(if (Test-Path (Join-Path $repo 'ui\dist\index.html')) { 'PASS' } else { 'FAIL' }) 'ui\dist\index.html'
  $bundle = Get-ChildItem (Join-Path $repo 'ui\dist\assets') -Filter '*.js' -ErrorAction SilentlyContinue | Select-Object -First 1
  $js = if ($bundle) { Get-Content $bundle.FullName -Raw } else { '' }
  $slots = @('sidebar.footer', 'composer.above', 'message.actions', 'panel')
  $missing = @($slots | Where-Object { $js -notmatch [regex]::Escape($_) })
  Row '界面带全部插槽名' $(if ($missing.Count -eq 0) { 'PASS' } else { 'FAIL' }) ("缺：" + ($missing -join ', '))
}

# ---------------------------------------------------------------- 分发

$sections = [ordered]@{
  '程序'   = 'Section-程序'
  '命令行' = 'Section-命令行'
  '服务'   = 'Section-服务'
  '包'     = 'Section-包'
  '插件'   = 'Section-插件'
  '替换'   = 'Section-替换'
  '压缩'   = 'Section-压缩'
  '前端'   = 'Section-前端'
}

$wanted = if ($Only -eq 'all') { @($sections.Keys) } else { @($Only -split ',' | ForEach-Object { $_.Trim() }) }
$unknown = @($wanted | Where-Object { -not $sections.Contains($_) })
if ($unknown.Count -gt 0) {
  Write-Host ("认不出的节：" + ($unknown -join ', '))
  Write-Host ("可用：" + (@($sections.Keys) -join ' / '))
  exit 2
}

Write-Host ''
foreach ($name in $wanted) {
  Write-Host ("── {0} " -f $name) -ForegroundColor Cyan
  $sw = [Diagnostics.Stopwatch]::StartNew()
  & $sections[$name]
  $sw.Stop()
  Write-Host ("   （{0:N1} 秒）" -f $sw.Elapsed.TotalSeconds)
}

Write-Host ''
Write-Host ("通过 {0} / 失败 {1} / 跳过 {2}" -f $script:pass, $script:fail, $script:skip)
if ($script:fail -gt 0) {
  Write-Host '失败项：' -ForegroundColor Red
  foreach ($one in $script:failed) { Write-Host "  - $one" }
}
# 这里以前是 `Get-Process ngu | Stop-Process -Force`（收尾顺手清），它会把**这台机器上
# 所有** ngu.exe 一起杀掉 —— 用户开着的窗口、别的对话进程、服务器入口都在内。每一节自己
# 起、自己收（Section-服务 末尾按 $proc.Id 杀），所以这里不需要任何全局清理。
exit $(if ($script:fail -gt 0) { 1 } else { 0 })
