# nguruvilu v2 安装程序
#
#   pwsh -NoProfile -File install.ps1              安装：复制 exe + 建快捷方式
#   pwsh -NoProfile -File install.ps1 -Dir D:\ngu  装到指定目录
#   pwsh -NoProfile -File install.ps1 -NoShortcut  只复制，不建快捷方式
#   pwsh -NoProfile -File install.ps1 -Uninstall   卸掉（快捷方式 + 安装目录）
#
# # 为什么只需要复制一个 exe
#
# 内核（lua/）和界面（ui/dist/）都编进二进制里了，运行时按需展开到
# `%USERPROFILE%\.nguruvilu\kernel\<指纹>\` 和 `...\ui\<指纹>\dist\`。
# 所以安装目录里干干净净只有一个 ngu.exe —— 卸载也就是删一个文件和两个快捷方式。
#
# # 想改内核的人不用重编
#
# 把 `lua\` 放到 exe 旁边（或者设 NGU_LUA 指过去），那份会**盖过**二进制里的；
# 界面同理（exe 旁边的 `ui\dist\` 优先）。安装程序不动这条路。

param(
  [string]$Dir = '',
  [switch]$NoShortcut,
  [switch]$Uninstall
)

$ErrorActionPreference = 'Stop'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$target = if ($Dir -ne '') { $Dir } else { Join-Path $env:LOCALAPPDATA 'nguruvilu' }
$exePath = Join-Path $target 'ngu.exe'
$desktop = [Environment]::GetFolderPath('Desktop')
$startMenu = Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs'
$shortcutName = 'Nguruvilu v2.lnk'

function Remove-Shortcuts {
  foreach ($folder in @($desktop, $startMenu)) {
    $one = Join-Path $folder $shortcutName
    if (Test-Path $one) { Remove-Item $one -Force; Write-Host "  删掉快捷方式 $one" }
  }
}

if ($Uninstall) {
  Write-Host '== 卸载'
  Remove-Shortcuts
  if (Test-Path $target) { Remove-Item $target -Recurse -Force; Write-Host "  删掉 $target" }
  Write-Host ''
  Write-Host '数据和设置没动：%USERPROFILE%\.nguruvilu（会话、包、设置都在那里）'
  exit 0
}

# ---------------------------------------------------------------- 找源
$source = Join-Path $here 'ngu.exe'
if (-not (Test-Path $source)) { $source = Join-Path $here 'target\release\ngu.exe' }
if (-not (Test-Path $source)) { throw "找不到 ngu.exe（在 $here 和 target\release\ 里都没有）" }

Write-Host '== 安装'
$info = Get-Item $source
Write-Host ("  源      {0}（{1:N0} 字节，{2}）" -f $source, $info.Length, $info.LastWriteTime)

# ---------------------------------------------------------------- 复制
New-Item -ItemType Directory -Force -Path $target | Out-Null
# 正在运行的话复制会失败：先提示，再尝试一次（Windows 允许覆盖正在运行的 exe 的
# 前提是没有进程持有它；这里直接说清楚比抛一句 access denied 好）。
Get-Process ngu -ErrorAction SilentlyContinue | Where-Object { $_.Path -eq $exePath } | ForEach-Object {
  Write-Host "  （先关掉正在运行的 $exePath，pid $($_.Id)）"
  Stop-Process -Id $_.Id -Force
  Start-Sleep -Milliseconds 400
}
Copy-Item $source $exePath -Force
$copied = Get-Item $exePath
Write-Host ("  装到    {0}（{1:N0} 字节）" -f $exePath, $copied.Length)

# 校验：哈希一致才算装好（复制中途被打断会得到一个半截 exe，而它能运行到一半才崩）
$hashSource = (Get-FileHash $source -Algorithm SHA256).Hash
$hashCopied = (Get-FileHash $exePath -Algorithm SHA256).Hash
if ($hashSource -ne $hashCopied) { throw "复制出来的 exe 和源不一致（$hashCopied ≠ $hashSource）" }
Write-Host ("  校验    sha256 {0} 一致" -f $hashCopied.Substring(0, 16))

# ---------------------------------------------------------------- 快捷方式
if (-not $NoShortcut) {
  $shell = New-Object -ComObject WScript.Shell
  foreach ($folder in @($desktop, $startMenu)) {
    if (-not (Test-Path $folder)) { continue }
    $one = Join-Path $folder $shortcutName
    $link = $shell.CreateShortcut($one)
    $link.TargetPath = $exePath
    $link.WorkingDirectory = $target
    $link.IconLocation = "$exePath,0"
    $link.Description = 'nguruvilu v2 —— 不带参数打开就是窗口模式'
    $link.Save()
    Write-Host "  快捷方式 $one"
  }
}

# ---------------------------------------------------------------- 自检
Write-Host ''
Write-Host '== 自检'
Push-Location $target
try {
  $version = & $exePath --version 2>&1 | Out-String
  Write-Host ("  {0}" -f $version.Trim())
} finally { Pop-Location }

Write-Host ''
Write-Host '装完了。双击桌面上的 Nguruvilu v2 即可。'
Write-Host "要改内核：把 lua\ 放到 $target\ 下面（或设 NGU_LUA），那份会盖过二进制里的。"
