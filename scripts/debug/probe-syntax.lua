-- 语法检查：把 <cwd>/lua 下每个 .lua 都 load 一遍（只编译不执行）。
local root = "I:/guruvilu-v2/lua"
local bad, count = 0, 0
local stack = { root }
while #stack > 0 do
  local dir = table.remove(stack)
  local entries = host.fs.list(dir)
  if entries then
    for _, entry in ipairs(entries) do
      local path = dir .. "/" .. entry.name
      if entry.is_dir then
        stack[#stack + 1] = path
      elseif entry.name:match("%.lua$") then
        count = count + 1
        local text = host.fs.read(path)
        if type(text) ~= "string" then
          print("READFAIL " .. path)
          bad = bad + 1
        else
          local chunk, err = load(text, "@" .. path)
          if chunk == nil then
            print("ERROR " .. path .. ": " .. tostring(err))
            bad = bad + 1
          end
        end
      end
    end
  end
end
print(("checked %d files, %d bad"):format(count, bad))
