#!/bin/bash
# 回滚到 v1。
#
# 关键认知：v1 是 **systemd 托管的**（ngu-serve.service），所以"杀进程"从来没意义 ——
# 杀了会被拉起来，这也是第一次切换"看起来成功、实际还是 v1"的原因。
# 真正的回滚 = 把 unit 恢复成备份 + restart。
set -u
UNIT=/etc/systemd/system/ngu-serve.service
BAK=$(ls -t /etc/systemd/system/ngu-serve.service.bak-pre-v2-* 2>/dev/null | head -1)
if [ -z "${BAK:-}" ]; then echo "找不到 unit 备份"; exit 1; fi
echo "用备份：$BAK"
sudo cp -a "$BAK" "$UNIT"
sudo systemctl daemon-reload
sudo systemctl restart ngu-serve.service
sleep 8
systemctl is-active ngu-serve.service
curl -s --max-time 8 -o /dev/null -w 'index http=%{http_code}\n' http://127.0.0.1:8088/
