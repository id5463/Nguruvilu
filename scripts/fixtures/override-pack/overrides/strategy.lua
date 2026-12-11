-- 顶掉 compact.strategy。它自己报一声，装载日志就是"它真的上来了"的证据。
local M = {}
M.marker = "override-pack 的压缩策略"
io.stderr:write("[override] compact.strategy 已替换（marker=" .. M.marker .. "）\n")
function M.run(_opts)
  return nil, "包说：这次不压缩"
end
return M
