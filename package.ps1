# 打一个可以拷走的最小目录：exe + lua + ui/dist + 启动.cmd + 版本戳。
#
# 为什么要有这个脚本，而不是手工复制：
#   * 手工复制会漏、会过期。上一次就是这样 —— 我把一个 02:27 的 exe 复制进
#     portable，之后又修了 home 的取法（12:45），但那个目录没人重新生成，
#     于是"双击还是同样的 404"。
#   * 版本戳（VERSION.txt）让"这个包是哪次构建"能被一眼看见，不必去比时间。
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

if ($Build) {
  Step 'cargo build --release --offline'
  & 'I:\cargo\bin\cargo.exe' build --release --offline
  if ($LASTEXITCODE -ne 0) { throw "cargo 编译失败（$LASTEXITCODE）" }

  Step 'ui: npm run build'
  Push-Location (Join-Path $repo 'ui')
  try {
    & npm run build
    if ($LASTEXITCODE -ne 0) { throw "前端构建失败（$LASTEXITCODE）" }
  } finally { Pop-Location }
}

$exe = Join-Path $repo 'target\release\ngu.exe'
if (-not (Test-Path $exe)) { throw "没有 $exe，先跑 -Build" }
if (-not (Test-Path (Join-Path $repo 'ui\dist\index.html'))) { throw 'ui/dist/index.html 不存在，先跑 -Build' }
if (-not (Test-Path (Join-Path $repo 'lua\init.lua'))) { throw 'lua/init.lua 不存在' }

Step "生成 $Out"
if (Test-Path $Out) {
  # 递归删除前先确认它是我们自己的产物：变量算错一次就能删掉别人一整目录。
  if ($Out -notmatch 'portable|dist|package') { throw "拒绝删除 $Out：名字不像打包产物" }
  Remove-Item $Out -Recurse -Force
}
New-Item -ItemType Directory -Force -Path $Out | Out-Null

Copy-Item $exe (Join-Path $Out 'ngu.exe') -Force
# robocopy 的 0-7 都是成功，8 以上才是错
$null = robocopy (Join-Path $repo 'lua') (Join-Path $Out 'lua') /E /R:1 /W:1 /NFL /NDL /NJH /NJS
if ($LASTEXITCODE -ge 8) { throw "复制 lua 失败（$LASTEXITCODE）" }
$null = robocopy (Join-Path $repo 'ui\dist') (Join-Path $Out 'ui\dist') /E /R:1 /W:1 /NFL /NDL /NJH /NJS
if ($LASTEXITCODE -ge 8) { throw "复制 ui/dist 失败（$LASTEXITCODE）" }
Copy-Item (Join-Path $repo '启动.cmd') $Out -Force

# 版本戳：这个包是哪次构建、哪个提交、exe 的 sha256
$commit = (& git rev-parse --short HEAD 2>$null)
$dirty = (& git status --porcelain 2>$null)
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
contents : ngu.exe + lua\ + ui\dist\ + launcher .cmd
data dir : %USERPROFILE%\.nguruvilu  (override with NGU_HOME)
"@ | Set-Content (Join-Path $Out 'VERSION.txt') -Encoding ASCII

$files = Get-ChildItem $Out -Recurse -File
$size = ($files | Measure-Object Length -Sum).Sum
Step ("完成：{0} 个文件，{1:N1} MB" -f $files.Count, ($size / 1MB))
Write-Host ("  路径：{0}" -f $Out)
Write-Host ("  双击：{0}" -f (Join-Path $Out '启动.cmd'))
Get-Content (Join-Path $Out 'VERSION.txt') | ForEach-Object { "  $_" }
