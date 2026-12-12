# 桌面端：把一个对话开成自己的进程 + 自己的窗口。
#
#   open-conversation.ps1 -Session 20261212-062845-37ae6f
#
# 实质只有一条命令：
#
#   ngu --session <id>
#
# 它做的是"一个进程 + 一个窗口 + 只服务这一个对话"（窗口模式本身会起一个只监听
# 127.0.0.1 的服务，并把会话钉死在这一条上）。服务器端对应的是
#
#   ngu --serve 0.0.0.0:<port> --session <id>
#
# 同一份二进制、同样钉住会话，区别只在"谁显示"。
#
# 为什么这个脚本只有十行：之前我写过一个"挑端口 + 起后台进程 + 记账 + 打开"的版本，
# 它自己会卡住（窗口进程继承调用方的 stdout 管道，上层一直等 EOF）。窗口模式既然
# 已经能自己起服务、自己钉会话，外面就只剩"启动一个进程"这一件事了。
param(
  [Parameter(Mandatory = $true)][string]$Session
)

$ErrorActionPreference = 'Stop'

$homeDir = if ($env:NGU_HOME) { $env:NGU_HOME } else { Join-Path $env:USERPROFILE '.nguruvilu' }
$exe = if ($env:NGU_EXE) { $env:NGU_EXE } else {
  $candidates = @(
    (Join-Path $homeDir 'ngu.exe'),
    (Join-Path $env:LOCALAPPDATA 'nguruvilu\ngu.exe'),
    (Join-Path (Split-Path -Parent $PSScriptRoot) 'ngu.exe')
  ) | Where-Object { Test-Path $_ }
  $candidates | Select-Object -First 1
}
if (-not $exe) { throw '找不到 ngu.exe：设 NGU_EXE 指向它' }

Write-Host "打开对话 $Session 的独立窗口（一个进程 + 一个窗口）"
# 直接起：不加任何重定向。
#
# 重定向（-RedirectStandardOutput）会让窗口进程持有额外的句柄，调用方等不到 EOF
# 就卡住 —— 实测卡了三次。不加重定向时脚本 0.6 秒返回，窗口自己活自己的。
$proc = Start-Process -FilePath $exe -ArgumentList @('--session', $Session) -PassThru
Start-Sleep -Seconds 2
if ($proc.HasExited) {
  Write-Host "窗口进程立刻退出了（exit=$($proc.ExitCode)）：这份二进制可能没有窗口模式" -ForegroundColor Yellow
} else {
  Write-Host "已打开：pid $($proc.Id)"
}
