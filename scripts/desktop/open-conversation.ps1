# 桌面端：把一个对话开成独立进程（和服务器端同一机制，只是这里用浏览器打开）。
#
#   open-conversation.ps1 -Session 20261212-062845-37ae6f
#   open-conversation.ps1 -Session <id> -Port 9150 -NoOpen
#
# 做的事和服务器上 ngu-conversation start 完全一样：
#   1. 挑一个空闲端口（或你指定）
#   2. setsid 等价物：Start-Process 单独起一份 ngu --serve 127.0.0.1:<port> --session <id>
#   3. 写 sessions/<id>/endpoint，让界面知道"这个对话在别的端口上"
#   4. 打开它
param(
  [Parameter(Mandatory = $true)][string]$Session,
  [int]$Port = 0,
  [switch]$NoOpen
)

$ErrorActionPreference = 'Stop'
$homeDir = if ($env:NGU_HOME) { $env:NGU_HOME } else { Join-Path $env:USERPROFILE '.nguruvilu' }
$exe = if ($env:NGU_EXE) { $env:NGU_EXE } else {
  $candidates = @(
    (Join-Path $homeDir 'ngu.exe'),
    (Join-Path (Split-Path -Parent $PSScriptRoot) 'ngu.exe'),
    (Join-Path $env:LOCALAPPDATA 'nguruvilu\ngu.exe')
  )
  ($candidates | Where-Object { Test-Path $_ } | Select-Object -First 1)
}
if (-not $exe) { throw '找不到 ngu.exe：设 NGU_EXE 指向它' }

$registry = Join-Path $homeDir 'peers.tsv'

function Get-Rows {
  if (-not (Test-Path $registry)) { return @() }
  Get-Content $registry -Encoding UTF8 | Where-Object { $_.Trim() -ne '' }
}

function Find-Row($id) {
  Get-Rows | Where-Object { ($_ -split "`t")[0] -eq $id } | Select-Object -First 1
}

function Test-Pid($procId) {
  if (-not $procId) { return $false }
  return $null -ne (Get-Process -Id ([int]$procId) -ErrorAction SilentlyContinue)
}

# 已经在跑就复用
$existing = Find-Row $Session
if ($existing) {
  $parts = $existing -split "`t"
  if (Test-Pid $parts[2]) {
    $url = "http://127.0.0.1:$($parts[1])/"
    Write-Host "已在运行：会话 $Session → $url (pid $($parts[2]))"
    if (-not $NoOpen) { Start-Process $url }
    return
  }
  # 记录在但进程死了：清掉这行
  (Get-Rows | Where-Object { ($_ -split "`t")[0] -ne $Session }) | Set-Content $registry -Encoding UTF8
}

# 挑端口：直接试绑，比 Get-NetTCPConnection 快得多（后者在部分环境会卡好几秒）。
function Test-FreePort([int]$candidate) {
  $listener = $null
  try {
    $listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, $candidate)
    $listener.Start()
    return $true
  } catch {
    return $false
  } finally {
    if ($listener) { $listener.Stop() }
  }
}

if ($Port -le 0) {
  $Port = 9120
  while ($Port -lt 9300 -and -not (Test-FreePort $Port)) { $Port++ }
  if ($Port -ge 9300) { throw '找不到空闲端口' }
}

$log = Join-Path $homeDir "conversation-$Session.log"
$env:NGU_HOME = $homeDir
$proc = Start-Process -FilePath $exe `
  -ArgumentList @('--serve', "127.0.0.1:$Port", '--session', $Session) `
  -RedirectStandardOutput $log -RedirectStandardError "$log.err" `
  -WindowStyle Hidden -PassThru
Start-Sleep -Seconds 3

if ($proc.HasExited) {
  Write-Host "起不来，看日志：$log" -ForegroundColor Red
  Get-Content "$log.err" -ErrorAction SilentlyContinue | Select-Object -Last 8
  exit 1
}

# 记账 + endpoint：界面靠 endpoint 跳到这个端口
Add-Content -Path $registry -Value ("{0}`t{1}`t{2}" -f $Session, $Port, $proc.Id) -Encoding UTF8
$sessionDir = Join-Path $homeDir "sessions\$Session"
New-Item -ItemType Directory -Force -Path $sessionDir | Out-Null
"http://127.0.0.1:$Port/" | Set-Content (Join-Path $sessionDir 'endpoint') -NoNewline -Encoding UTF8

$url = "http://127.0.0.1:$Port/"
Write-Host "已启动：会话 $Session → $url (pid $($proc.Id))"
Write-Host "日志：$log"
if (-not $NoOpen) { Start-Process $url }
