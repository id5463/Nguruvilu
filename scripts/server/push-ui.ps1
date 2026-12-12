# 带 sha256 校验的界面上传：不一致就换个名字重传（续传脚本会往尾部写垃圾）
param(
  [string]$Local = 'I:\guruvilu-v2\tmp\ui-dist.tgz'
)
$ErrorActionPreference = 'Stop'
$sha = (Get-FileHash $Local -Algorithm SHA256).Hash.ToLower()
$short = $sha.Substring(0, 8)
Write-Output "  本地 sha256 = $sha"
Push-Location 'I:\guruvilu\test-scratch'
try {
  $ok = $false
  for ($i = 1; $i -le 3; $i++) {
    $remote = "/home/ubuntu/guruvilu2/ui-dist-$short-$i.tgz"
    Write-Output "  第 $i 次上传 → $remote"
    & python remote-put-resume.py $Local $remote 2>&1 | Select-Object -Last 1 | ForEach-Object { Write-Output "    $_" }
    $out = & python remote-exec.py "sha256sum $remote" 40 2>&1
    $remoteSha = ($out | Where-Object { $_ -match '^[0-9a-f]{64}' } | Select-Object -First 1)
    if ($remoteSha) { $remoteSha = $remoteSha.Split(' ')[0].Trim() }
    Write-Output "    远端 sha256 = $remoteSha"
    if ($remoteSha -eq $sha) { Write-Output '    一致 ✅'; $ok = $true; $good = $remote; break }
    Write-Output '    不一致，重传'
  }
  if (-not $ok) { Write-Output '  三次都失败'; exit 1 }

  # 校验通过才解包
  $cmd = "rm -rf /home/ubuntu/guruvilu2/ui && mkdir -p /home/ubuntu/guruvilu2/ui && tar -xzf $good -C /home/ubuntu/guruvilu2/ui && echo '--- 解包后 ---' && ls /home/ubuntu/guruvilu2/ui/dist && ls /home/ubuntu/guruvilu2/ui/dist/assets | head -3 && echo '--- 站点 ---' && curl -s --max-time 6 http://127.0.0.1:8088/ | grep -o 'assets/index-[^\"]*\.js' | head -1 && curl -s --max-time 6 -o /dev/null -w 'assets http=%{http_code}\n' http://127.0.0.1:8088/assets/\$(ls /home/ubuntu/guruvilu2/ui/dist/assets | grep -E '\.js\$' | head -1)"
  & python remote-exec.py $cmd 120 2>&1 | Select-Object -First 16 | ForEach-Object { Write-Output "  $_" }
} finally {
  Pop-Location
}
