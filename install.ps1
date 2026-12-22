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
#
# # 为什么 -Uninstall 要限制能删的目录
#
# `Remove-Item $target -Recurse -Force` 里的 $target 是 `-Dir` 的原值，也就是**用户输入**。
# 变量算错一次（-Dir . / -Dir D:\ / -Dir $env:USERPROFILE）就是删掉一整棵树 —— 同仓库的
# package.ps1 早先为同一类事写下过一句"变量算错一次就能删掉别人一整目录"。所以卸载前
# 必须过三道检查：不是盘根、不是用户家目录、叶名像我们自己的安装目录。装到别处的人
# 仍然能卸（-Dir 过的路径自己知道），只是名字必须长得像"我们的目录"。

param(
  [string]$Dir = '',
  [switch]$NoShortcut,
  [switch]$Uninstall
)

$ErrorActionPreference = 'Stop'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$target = if ($Dir -ne '') { $Dir } else { Join-Path $env:LOCALAPPDATA 'nguruvilu' }
$targetFull = [IO.Path]::GetFullPath($target)
$exePath = Join-Path $target 'ngu.exe'
$desktop = [Environment]::GetFolderPath('Desktop')
$startMenu = Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs'
$shortcutName = 'Nguruvilu v2.lnk'

function Remove-Shortcuts {
  # 只删**指向这次要卸的那个目录**的快捷方式。
  #
  # 早先这里不看指向：`-Uninstall -Dir D:\my-ngu` 也会把装在
  # %LOCALAPPDATA%\nguruvilu 的那份的桌面/开始菜单快捷方式一起删掉。实测踩到过：
  # 为一个沙箱目录跑 -Uninstall，本机真实安装的两条快捷方式就没了（链接名是固定串，
  # 而 -Dir 是用户输入 —— 和"删掉别人一整目录"是同一类事，见文件头那段）。
  # 读不出指向（.lnk 损坏 / 建不出 WScript.Shell）时**不删**：宁可不卸快捷方式，
  # 也不要删掉指向别处的那个。
  $shell = $null
  foreach ($folder in @($desktop, $startMenu)) {
    $one = Join-Path $folder $shortcutName
    if (-not (Test-Path $one)) { continue }
    $here = $false
    try {
      if (-not $shell) { $shell = New-Object -ComObject WScript.Shell }
      $link = $shell.CreateShortcut($one)
      $to = $link.TargetPath
      if ($to) {
        $here = [IO.Path]::GetFullPath($to).StartsWith($targetFull.TrimEnd('\') + '\', 'OrdinalIgnoreCase')
      }
    } catch { $here = $false }
    if ($here) {
      Remove-Item $one -Force; Write-Host "  删掉快捷方式 $one（指向 $targetFull）"
    } else {
      Write-Host "  留着快捷方式 $one：它不指向 $targetFull"
    }
  }
}

if ($Uninstall) {
  Write-Host '== 卸载'
  # 递归删除前的三道检查（见文件头"为什么 -Uninstall 要限制能删的目录"）。
  # 名字不像我们的目录就拒绝 —— 宁可不卸，也不要删错东西。
  if ($targetFull -match '^[A-Za-z]:\\?$') { throw "拒绝删除 $targetFull：这是盘根" }
  if ($targetFull.TrimEnd('\') -ieq ([IO.Path]::GetFullPath($env:USERPROFILE)).TrimEnd('\')) {
    throw "拒绝删除 $targetFull：这是用户家目录"
  }
  if ((Split-Path -Leaf $targetFull) -notmatch 'nguruvilu|^ngu') {
    throw "拒绝删除 $targetFull：目录名不像本程序的安装目录（-Dir 是用错的？）"
  }
  # 目录里没有 ngu.exe 也不删：那说明这个路径不是我们装过的地方（或已经清空）。
  if ((Test-Path $target) -and -not (Test-Path $exePath) -and -not (Test-Path (Join-Path $target 'VERSION.txt'))) {
    throw "拒绝删除 $target：里面没有 ngu.exe，不像是本程序的安装目录"
  }
  Remove-Shortcuts
  if (Test-Path $target) { Remove-Item $target -Recurse -Force; Write-Host "  删掉 $target" }
  Write-Host ''
  Write-Host '数据和设置没动：%USERPROFILE%\.nguruvilu（会话、包、设置都在里面）'
  exit 0
}

# ---------------------------------------------------------------- 找源
$source = Join-Path $here 'ngu.exe'
# cargo 的产物在 CARGO_TARGET_DIR（用户环境变量里设的是 C:\ngu-target，SSD）。
# 早先只找仓库里相对的 target\release\ngu.exe —— 那个路径通常不存在（target 被环境变量
# 挪到了 C:\ngu-target），于是"仓库里明明编好了"这里却说找不到。
$targetDir = if ($env:CARGO_TARGET_DIR) { $env:CARGO_TARGET_DIR } else { 'C:\ngu-target' }
if (-not (Test-Path $source)) {
  foreach ($one in @((Join-Path $targetDir 'release\ngu.exe'), (Join-Path $here 'target\release\ngu.exe'))) {
    if (Test-Path $one) { $source = $one; break }
  }
}
if (-not (Test-Path $source)) {
  throw "找不到 ngu.exe（在 $here、$targetDir\release\、$here\target\release\ 里都没有）"
}

Write-Host '== 安装'
$info = Get-Item $source
Write-Host ("  源      {0}（{1:N0} 字节，{2}）" -f $source, $info.Length, $info.LastWriteTime)

# ---------------------------------------------------------------- 复制
New-Item -ItemType Directory -Force -Path $target | Out-Null
# **不杀正在跑的进程**：Windows 不许覆盖正在运行的 exe，但允许把它改名（同卷）。
# 路径被占时把旧 exe 挪成 ngu.old-<时间>.exe（它继续跑着，直到用户自己关掉），新的放到
# 原位 —— 下次启动 / 双击快捷方式拿到的就是新的。以前这里 Stop-Process 全杀：
# 用户开着的窗口和正在跑的那一轮对话会直接被掐断。
#
# 先给旧 exe 留一份可回退的备份（不只是"装不上时"，而是**装完校验**不过时也能退回去）：
# 这是上一版漏掉的那半 —— 校验失败只 throw，旧 exe 已经被覆盖没了。
$backup = $null
$oldPath = Join-Path $target ("ngu.old-{0}.exe" -f (Get-Date -Format 'yyyyMMdd-HHmmss'))
if (Test-Path $exePath) {
  # ① 先试着**复制**一份旧 exe 当备份（复制得出来就说明它没被占）。有了这份，下面校验
  #    不过时才能退回去 —— 上一版这里只 throw，旧 exe 已经被覆盖没了。
  try { Copy-Item $exePath $oldPath -Force; $backup = $oldPath } catch { }
  try {
    Copy-Item $source $exePath -Force
  } catch {
    # ② 复制不进去 = 旧 exe 正被运行的那个进程占着（Windows 不许覆盖正在运行的 exe，
    #    但允许把它改名，同卷）。改名到一个唯一的名字：它继续跑着，新的放到原位。
    #    旧名字 `ngu.old.exe` 可能被上一轮的进程占着（"当文件已存在时，无法创建该文件"
    #    ——实测过一次），所以名字里带时间戳。
    try {
      Move-Item -Force $exePath $oldPath
      $backup = $oldPath
      Copy-Item $source $exePath -Force
      Write-Host "  （正在运行的旧 exe 挪到 $oldPath —— 没有杀任何进程；它关掉后可以删）"
    } catch {
      throw "装不进去：$exePath 被占用且挪不开（$($_.Exception.Message)）"
    }
  }
} else {
  Copy-Item $source $exePath -Force
}
$copied = Get-Item $exePath
Write-Host ("  装到    {0}（{1:N0} 字节）" -f $exePath, $copied.Length)

# 校验：哈希一致才算装好（复制中途被打断会得到一个半截 exe，而它能运行到一半才崩）。
# 不一致就**回退**：把备份挪回原位，并把新的那份删掉；能做回退就别让用户手上留一个坏 exe。
$hashSource = (Get-FileHash $source -Algorithm SHA256).Hash
$hashCopied = (Get-FileHash $exePath -Algorithm SHA256).Hash
if ($hashSource -ne $hashCopied) {
  $rolled = $false
  if ($backup -and (Test-Path $backup)) {
    try {
      Move-Item -Force $backup $exePath
      $rolled = $true
    } catch { }
  }
  if ($rolled) { throw "复制出来的 exe 和源不一致（已回退到旧文件）" }
  throw "复制出来的 exe 和源不一致（$hashCopied ≠ $hashSource），且没有可回退的备份 —— 手工重装"
}
Write-Host ("  校验    sha256 {0} 一致" -f $hashCopied.Substring(0, 16))

# 校验过了，备份就没用了：删掉，免得每次安装都在安装目录里留一个旧 exe。
# （删不掉就留着 —— 可能正被运行的那个进程占着，下次安装会顺手清。）
if ($backup -and (Test-Path $backup)) { try { Remove-Item $backup -Force -ErrorAction Stop } catch { } }

# 顺手清掉已经没人占用的旧 exe 备份（在跑的那些删不掉，跳过就好）。
Get-ChildItem $target -Filter 'ngu.old*.exe' -ErrorAction SilentlyContinue | ForEach-Object {
  try { Remove-Item $_.FullName -Force -ErrorAction Stop } catch { }
}

# ---------------------------------------------------------------- 快捷方式
if (-not $NoShortcut) {
  $shell = New-Object -ComObject WScript.Shell
  foreach ($folder in @($desktop, $startMenu)) {
    if (-not (Test-Path $folder)) { continue }
    $one = Join-Path $folder $shortcutName
    # 用 -LiteralPath：路径里的方括号/空格不该被当通配符（快捷方式名是固定串，但目录可能带 '['）。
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
Push-Location -LiteralPath $target
try {
  # PS 5.1 的 `$ErrorActionPreference = 'Stop'` 会把**原生命令**写到 stderr 的任何一行
  # 当成终止错误：新版 exe 首次启动会往 stderr 打一行 `[kernel] 内核来自二进制…`
  # （仅第一次展开时打），`& $exePath --version 2>&1` 于是变成 NativeCommandError，
  # 装完最后一步红字报错。--version 走的是 stdout，stderr 只是提示音 ——
  # 这里临时放宽为 Continue 并只取 stdout，提示单独打出来。
  $prev = $ErrorActionPreference
  $ErrorActionPreference = 'Continue'
  try {
    $version = & $exePath --version 2>$null | Out-String
  } finally { $ErrorActionPreference = $prev }
  Write-Host ("  {0}" -f $version.Trim())
} finally { Pop-Location }

Write-Host ''
Write-Host '装完了。双击桌面上的 Nguruvilu v2 即可。'
Write-Host "要改内核：把 lua\ 放到 $target\ 下面（或设 NGU_LUA），那份会盖过二进制里的。"
