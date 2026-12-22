# 打一个可以拷走的最小目录：ngu.exe + 启动.cmd + VERSION.txt。
#
# 为什么要有这个脚本，而不是手工复制：
#   * 手工复制会漏、会过期。上一次就是这样 —— 我把一个 02:27 的 exe 复制进
#     portable，之后又修了 home 的取法（12:45），但那个目录没人重新生成，
#     于是"双击还是同样的 404"。
#   * 版本戳（VERSION.txt）让"这个包是哪次构建"能被一眼看见，不必去比时间。
#
# # 包里的东西为什么只有 exe + .cmd + VERSION.txt（而不是 exe + lua + ui/dist）
#
# 内核（lua/）和界面（ui/dist/）都被 build.rs 编进二进制了（运行时按需展开到
# %USERPROFILE%\.nguruvilu\kernel\<指纹>\ 与 ...\ui\<指纹>\dist\），所以可搬目录里再放
# 一份 lua/ 和 ui/dist 是重复的，还会过期 —— 而"过期"这个坑正是这个脚本存在的理由。
# 想改内核的人把 lua\ 放到 exe 旁边（或设 NGU_LUA），那份会盖过二进制里的，不用重编。
# （早先这脚本是 exe + lua + ui/dist 一起拷的，后来内嵌落地了；头部注释有一段时间还
# 写着旧行为，别被它带回去。）
#
# # 什么不该进包
#
# 密钥（credentials.json）、settings.json、日志、tmp/、node_modules 都不进 —— 它们要么
# 是本机私有状态，要么是不该随包走的临时物。这里只逐个 Copy-Item 三样东西，**不用**
# "把仓库整个拷过去再删几个"的写法，所以不会顺带把那些东西带进来。
#
# 用法：
#   pwsh -File package.ps1              # 只打包，不重编
#   pwsh -File package.ps1 -Build       # 先编 Rust 和前端，再打包
#   pwsh -File package.ps1 -Out D:\x    # 指定输出根目录

param(
  [switch]$Build,
  [string]$Out = 'I:\guruvilu-v2\portable'
)

$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $MyInvocation.MyCommand.Path
Set-Location $repo

function Step($text) { Write-Host "== $text" -ForegroundColor Cyan }

# cargo 的产物落在 CARGO_TARGET_DIR（用户环境变量里设的是 C:\ngu-target，SSD）。
# 早先这里写死 `target\release\ngu.exe`（仓库里那个相对路径）—— 于是 -Build 编完成功、
# 紧接着就抛"没有 target\release\ngu.exe"：target 从来不在仓库里，它在 C:\ngu-target。
# 现在按"环境变量 → C:\ngu-target → 仓库内 target"的顺序找一个真实的 release 目录。
$targetDir = if ($env:CARGO_TARGET_DIR) { $env:CARGO_TARGET_DIR } else { 'C:\ngu-target' }
if ($targetDir -match '^[Ii]:') {
  # 规矩是 target 放 SSD，别往 I:（HDD）写。这里不改环境（用户可能是有意设的），只说一句。
  Write-Host "  注意：CARGO_TARGET_DIR=$targetDir 在 I:（HDD）上 —— 规矩是放 SSD，编译会慢很多" -ForegroundColor Yellow
}
$exeCandidates = @(
  (Join-Path $targetDir 'release\ngu.exe'),
  (Join-Path $repo 'target\release\ngu.exe')
)

if ($Build) {
  Step 'cargo build --release --offline'
  $cargo = if (Test-Path 'I:\cargo\bin\cargo.exe') { 'I:\cargo\bin\cargo.exe' } else { 'cargo' }
  & $cargo build --release --offline
  if ($LASTEXITCODE -ne 0) { throw "cargo 编译失败（$LASTEXITCODE）" }

  Step 'ui: npm run build'
  Push-Location (Join-Path $repo 'ui')
  try {
    & npm run build
    if ($LASTEXITCODE -ne 0) { throw "前端构建失败（$LASTEXITCODE）" }
  } finally { Pop-Location }
}

$exe = $exeCandidates | Where-Object { Test-Path $_ } | Select-Object -First 1
if (-not $exe) {
  throw "找不到 release 的 ngu.exe（找过：$($exeCandidates -join ' , ')）—— 先跑 -Build"
}
Write-Host "  exe: $exe（$((Get-Item $exe).LastWriteTime)）"
if (-not (Test-Path (Join-Path $repo 'ui\dist\index.html'))) { throw 'ui/dist/index.html 不存在，先跑 -Build' }
if (-not (Test-Path (Join-Path $repo 'lua\init.lua'))) { throw 'lua/init.lua 不存在' }

Step "生成 $Out"
# 递归删除前先确认它是我们自己的产物：变量算错一次就能删掉别人一整目录。
# 三条一起看：FullPath 不是盘根、名字像打包产物、它不是仓库根（否则 -Out . 会把仓库删掉）。
$outFull = [IO.Path]::GetFullPath($Out)
if ($outFull -match '^[A-Za-z]:\\?$') { throw "拒绝删除 $outFull：这是盘根" }
if ($Out -notmatch 'portable|dist|package') { throw "拒绝删除 $Out：名字不像打包产物" }
if ($outFull.TrimEnd('\') -ieq $repo.TrimEnd('\')) { throw "拒绝删除 $outFull：这是仓库根" }
if (Test-Path $Out) {
  Remove-Item $Out -Recurse -Force
}
New-Item -ItemType Directory -Force -Path $Out | Out-Null

# 只有三样：exe、启动脚本、版本戳。内核和界面在 exe 里（见文件头的"为什么"）。
Copy-Item $exe (Join-Path $Out 'ngu.exe') -Force
Copy-Item (Join-Path $repo '启动.cmd') $Out -Force

# 版本戳：这个包是哪次构建、哪个提交、exe 的 sha256
# git 不在 PATH 里不该让打包失败（$ErrorActionPreference='Stop' 下 `& git` 会直接抛），
# 所以每条都包一层 try；拿不到就写 unknown，VERSION.txt 照样出得来。
$commit = try { (& git rev-parse --short HEAD 2>$null) } catch { 'unknown' }
if (-not $commit) { $commit = 'unknown' }
$dirty = try { (& git status --porcelain 2>$null) } catch { @() }
$built = (Get-Item $exe).LastWriteTime
$sha = (Get-FileHash (Join-Path $Out 'ngu.exe') -Algorithm SHA256).Hash

# VERSION.txt 故意是纯 ASCII：它会被 启动.cmd 里的 `type` 直接打到控制台，而
# 控制台的代码页是 936（中文 Windows），UTF-8 中文进去就是一朵乱码 —— 而那行
# 字存在的意义恰恰是"让人一眼看清这是哪一份"，看不懂等于没有。
@"
nguruvilu v2 portable
packaged : $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
exe built: $built
git      : $commit$(if ($dirty) { ' (dirty working tree)' } else { ' (clean)' })
exe sha  : $sha
contents : ngu.exe (kernel + ui embedded) + launcher .cmd
data dir : %USERPROFILE%\.nguruvilu  (override with NGU_HOME)
"@ | Set-Content (Join-Path $Out 'VERSION.txt') -Encoding ASCII

$files = Get-ChildItem $Out -Recurse -File
$size = ($files | Measure-Object Length -Sum).Sum
Step ("完成：{0} 个文件，{1:N1} MB" -f $files.Count, ($size / 1MB))
Write-Host ("  路径：{0}" -f $Out)
Write-Host ("  双击：{0}" -f (Join-Path $Out '启动.cmd'))
Get-Content (Join-Path $Out 'VERSION.txt') | ForEach-Object { "  $_" }
