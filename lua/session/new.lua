-- 建会话：定 id、定模型，把 header 写成 JSONL 的第一行。
--
-- 为什么 id 和 header 在同一处定下来：id 同时是文件名和 header 里的字段，分两处
-- 生成迟早会出现"文件名是 A、内容里写着 B"的会话，而这种会话 list/read 只能靠猜
-- 哪个才对。

local M = {}

-- 契约 3.5 的 host.now 宿主还没装。没有毫秒就先只精确到秒：少三位精度，比这个
-- 模块在宿主补齐之前根本不能跑要好；补齐之后这里自动恢复毫秒。
local function now_ms()
  return host.now and host.now() or os.time() * 1000
end

local function iso(ms)
  return os.date("!%Y-%m-%dT%H:%M:%S", ms // 1000) .. (".%03dZ"):format(ms % 1000)
end

local function new_id(ms)
  local stamp = os.date("!%Y%m%d-%H%M%S", ms // 1000)
  -- 不在这里播种：Lua 5.4+ 启动时已经用 OS 熵播过，而 `math.random` 的种子是
  -- 全进程一条流，重播会顺手改掉别的模块拿到的随机序列。
  return stamp .. ("-%06x"):format(math.random(0, 0xFFFFFF))
end

local function sessions_dir()
  local home = host.home
  if type(home) ~= "string" or home == "" then
    error("session.new: 没有 home 目录，宿主没给 host.home", 3)
  end
  return home .. "/sessions"
end

-- 只有 model 是硬要求：没有模型这个会话就无从发起请求，而 cwd 可以稍后由调用方
-- 建好工作区再补。
function M.new(opts)
  if type(opts) ~= "table" then
    error("session.new: 参数必须是一张表 { model, cwd }", 2)
  end
  local model = opts.model
  if type(model) ~= "string" or model == "" then
    error("session.new: 需要 model（这个会话用哪个模型跑）", 2)
  end

  -- 只取一次时钟：id 的时间戳和 created_at 差一秒，会话就会显得"创建于上一秒"。
  local ms = now_ms()
  local created_at = iso(ms)
  -- 调用方可以指定 id：一条对话一个进程时，入口转过来的请求里带的就是那个 id
  -- （seed 生成、界面已经在用的那个），必须沿用它，否则界面找不到自己刚开的对话。
  local id = opts.id
  if type(id) ~= "string" or id == "" or id:find("[/\\]") or id:find("%.%.") then
    id = new_id(ms)
  end
  local cwd = opts.cwd

  local dir = sessions_dir()
  -- 子代理的会话：打上标记，清单（session.list）会跳过 —— 它们不是"人的对话"。
  local subagent = os.getenv("NGU_SUBAGENT") == "1"
  local header = {
    type = "header",
    id = id,
    created_at = created_at,
    -- list 按 updated_at 排序；新建的会话两者相同，之后由 append 推着走。
    updated_at = created_at,
    cwd = cwd,
    model = model,
    delegate = subagent or nil,
  }

  local line, encode_err = host.json_encode(header)
  if not line then
    return nil, ("session.new: header 编码失败：%s"):format(tostring(encode_err))
  end

  local made, mkdir_err = host.fs.mkdirp(dir)
  if not made then
    return nil, ("session.new: 建不了 %s：%s"):format(dir, tostring(mkdir_err))
  end

  -- write 而不是 append：header 必须是文件第一行，且要一次原子落盘（中途崩掉会
  -- 留下一个没有 header 的文件，list 就再也认不出它）。后续消息归 append。
  local path = dir .. "/" .. id .. ".jsonl"
  -- 同一秒里 24 位随机后缀能撞（生日界约 4k 个会话/秒才明显），而 write 是覆盖：
  -- 撞了就是静默吞掉另一段对话。宁可报错让调用方重试。
  if host.fs.exists(path) then
    return nil, ("session.new: %s 已经存在，换个 id 重试"):format(path)
  end
  local wrote, write_err = host.fs.write(path, line .. "\n")
  if not wrote then
    return nil, ("session.new: 写不了 %s：%s"):format(path, tostring(write_err))
  end

  return {
    id = id,
    model = model,
    cwd = cwd,
    created_at = created_at,
    messages = {},
  }
end

return M
