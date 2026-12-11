local M = {}
M.marker = "override-pack 的窗口表"
io.stderr:write("[override] window 已替换（marker=" .. M.marker .. "）\n")
function M.of(_model)
  return 4096, "override-pack"
end
return M
