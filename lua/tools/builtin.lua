-- 基础工具的声明：名字、说明、参数 schema、处理函数。
--
-- # 为什么声明在这里而不是各工具文件里
--
-- `tools/read.lua` 只管"读一个文件"，它不该同时管"模型看到的工具说明长什么样"。
-- 说明是给人看的接口契约，改一次要连着改 schema；把它集中在一处，改说明时
-- 不会漏掉某一个工具。
--
-- 每个工具文件导出一个 `M.<name>(args)`；这里把它们包成注册表要的形状。

local M = {}

local function mod(name)
  local ok, module = pcall(require, "tools." .. name)
  if not ok then
    -- 以前这里静默返回 nil：一个工具文件有语法错，模型就**看不到这个工具**，
    -- 于是它只能绕道用 bash 去调 —— 而我们这边一个字都不会说。
    -- 现在至少留一句到 stderr。
    io.stderr:write("[tools] tools/" .. name .. ".lua 加载失败：" .. tostring(module) .. "\n")
    return nil
  end
  return module
end

--- 注册表要的 `{name, description, schema, handler}`。
local function entry(name, description, schema, handler)
  return {
    name = name,
    description = description,
    schema = schema,
    handler = handler,
  }
end

local function from(module_name, tool_name, description, schema)
  local module = mod(module_name)
  if module == nil then
    return nil
  end
  local handler = module[tool_name] or module.run or module.call
  if type(handler) ~= "function" then
    return nil
  end
  return entry(tool_name, description, schema, handler)
end

--- 全部基础工具。缺哪个就少哪一个，不报错：内核不装 `tools/bash` 也能跑。
function M.all()
  local out = {}

  local read = from("read", "read",
    "读一个文件。可以用 from/count 只读一段，避免把大文件全部吃进上下文。",
    {
      type = "object",
      properties = {
        path = { type = "string", description = "文件路径" },
        from = { type = "integer", description = "从第几行开始（1 起）" },
        count = { type = "integer", description = "读多少行，0 表示读到末尾" },
      },
      required = { "path" },
    })
  if read then out[#out + 1] = read end

  local write = from("write", "write",
    "原子地写一个文件：写临时文件再换名，中途崩了不会留下半截。",
    {
      type = "object",
      properties = {
        path = { type = "string", description = "文件路径" },
        text = { type = "string", description = "完整内容" },
      },
      required = { "path", "text" },
    })
  if write then out[#out + 1] = write end

  local edit = from("edit", "edit",
    "把一个字符串替换成另一个。`old` 必须在文件里唯一出现，否则报错而不是猜。",
    {
      type = "object",
      properties = {
        path = { type = "string", description = "文件路径" },
        old = { type = "string", description = "要被替换的原文（必须唯一）" },
        new = { type = "string", description = "替换成什么" },
      },
      required = { "path", "old", "new" },
    })
  if edit then out[#out + 1] = edit end

  local bash = from("bash", "bash",
    "执行一条命令。输出过长时会说明截断，不静默省略。",
    {
      type = "object",
      properties = {
        command = { type = "string", description = "要执行的命令" },
        cwd = { type = "string", description = "工作目录" },
        timeout = { type = "integer", description = "超时秒数" },
      },
      required = { "command" },
    })
  if bash then out[#out + 1] = bash end

  local read_skill = from("read_skill", "read_skill",
    "读一个技能的正文（SKILL.md）。`name` 用系统提示里技能清单反引号中的那个名字。",
    {
      type = "object",
      properties = {
        name = { type = "string", description = "技能名，如 ticket-protocol" },
      },
      required = { "name" },
    })
  if read_skill then out[#out + 1] = read_skill end

  -- 包操作：模型自己看这段对话有哪些包、装、撤。这是"对话中途换包"的入口之一
  -- （另外两个是界面按钮、以及 `dispatch` 上的钩子）。
  local pack = from("pack", "pack",
    "看/改这段对话看得见的包。action=list 看清单，load 重新装一遍（幂等），unload 停掉并摘掉这个包的工具。",
    {
      type = "object",
      properties = {
        action = { type = "string", enum = { "list", "load", "unload" }, description = "做什么" },
        name = { type = "string", description = "包名（unload 必填）" },
      },
      required = { "action" },
    })
  if pack then out[#out + 1] = pack end

  -- 派子任务：落到后台 job 上（delegate_models 看供应商/模型，delegate_list 看历史）。
  local delegate = from("delegate", "delegate",
    "把一件能独立说清的任务派给一个干净的子代理（后台 job 上跑，立刻返回；子进程是完整 agent，有自己的会话/工具/回合）。它看不到这段对话，任务必须自带全部背景。完成会自动回传；看进度用 delegate_check，清单用 delegate_list，供应商/模型用 delegate_models。",
    {
      type = "object",
      properties = {
        task = { type = "string", description = "完整任务，自成一体" },
        cwd = { type = "string", description = "它在哪里跑" },
        packs = { type = "string", description = "它看得见哪些包：none / all / 逗号分隔（默认 all，跟父对话启用的一样）" },
        provider = { type = "string", description = "供应商 id（先 delegate_models 看；不给跟当前路由）" },
        model = { type = "string", description = "这个子代理用哪个模型（不给跟全局设置一样；不会动 settings.json）" },
        name = { type = "string", description = "给子代理起名，同时当会话 id（1~24 字、无空格/斜杠；不给就用默认短号 1,2,3…）" },
        session = { type = "string", description = "续传/再对话：子代理的会话 id（短号或名字）" },
        job = { type = "string", description = "同上，用 job 号续到同一个子代理" },
      },
      required = { "task" },
    })
  if delegate then out[#out + 1] = delegate end

  local check = from("delegate", "delegate_check",
    "读一个子代理的进度：是否结束、退出码、调了几次工具、它最后说了什么。参数 job / session / name / id / log 任意一个能定位就行。",
    {
      type = "object",
      properties = {
        job = { type = "string", description = "delegate 返回的 job 号，如 job-7" },
        session = { type = "string", description = "子代理的会话 id（短号/名字）" },
        name = { type = "string", description = "子代理的名字" },
        id = { type = "string", description = "会话 id 或名字（同 session/name）" },
        log = { type = "string", description = "或者直接给日志路径" },
        tail = { type = "integer", description = "只显示末尾多少字，默认 1200" },
      },
    })
  if check then out[#out + 1] = check end

  local list = from("delegate", "delegate_list",
    "看这个对话派过多少个子代理、分别是什么、还在跑还是结束（退出码）。",
    {
      type = "object",
      properties = {
        all = { type = "boolean", description = "列全部（默认只看当前对话派的）" },
      },
    })
  if list then out[#out + 1] = list end

  local dmodels = from("models", "delegate_models",
    "看 delegate 能用哪些供应商与模型调用名（只报真实来源：当前路由、当前网关 /models 缓存的 id、settings.providers 里显式写的；另附 base_url/api 与 key 有/无/来源，不显示 key 值）。model 参数要填调用名，不是展示名。派跨供应商子代理前先调它。",
    { type = "object", properties = {} })
  if dmodels then out[#out + 1] = dmodels end

  -- 后台作业（delegate 也跑在它上面）；模型可以直接 job_start 一条长命令，notify=1 完会自动回传。
  local job_start = from("job_tools", "job_start",
    "起一个后台作业（一条命令），立刻返回 job 号。notify=true 时跑完自动回传（下一轮收到【后台作业完成】）。用 job_output 读输出，job_list 看清单，job_kill 停。",
    {
      type = "object",
      properties = {
        command = { type = "string", description = "要跑的命令行（POSIX 壳：Git Bash / sh）" },
        cwd = { type = "string", description = "工作目录" },
        notify = { type = "boolean", description = "true=结算后自动回传并唤醒本对话" },
      },
      required = { "command" },
    })
  if job_start then out[#out + 1] = job_start end

  local job_list = from("job_tools", "job_list",
    "列出后台作业（job 号、是否在跑/退出码、是否 notify、命令）。",
    { type = "object", properties = {} })
  if job_list then out[#out + 1] = job_list end

  local job_output = from("job_tools", "job_output",
    "读一个后台作业的输出（可等待）：wait_ms 给了就最多等这么久再读；tail 是最后多少行。",
    {
      type = "object",
      properties = {
        id = { type = "string", description = "job 号，如 job-3" },
        wait_ms = { type = "integer", description = "最多等多少毫秒（默认 0=不等）" },
        tail = { type = "integer", description = "最后多少行，默认 60" },
      },
      required = { "id" },
    })
  if job_output then out[#out + 1] = job_output end

  local job_kill = from("job_tools", "job_kill",
    "停掉一个后台作业（按 pid 整棵进程树杀）。",
    {
      type = "object",
      properties = { id = { type = "string", description = "job 号" } },
      required = { "id" },
    })
  if job_kill then out[#out + 1] = job_kill end

  -- 读图：把本机图片读进对话给模型看（默认开；大图自动压）。
  local read_image = from("image", "read_image",
    "读一张本机的图片给模型看（PNG/JPEG/GIF/WebP）。大图会自动压缩；detail=low 更省 token。",
    {
      type = "object",
      properties = {
        path = { type = "string", description = "图片路径" },
        detail = { type = "string", enum = { "low", "high", "original", "auto" }, description = "low 更省 token；不给按原图" },
      },
      required = { "path" },
    })
  if read_image then out[#out + 1] = read_image end

  -- 翻这段对话的原始记录：压缩/剪枝只改当前视图，原文都在会话文件里。
  local history = from("history", "history",
    "翻这段对话的原始记录（含被压缩/剪枝掉的旧消息，原文一直在会话文件里）。默认读最近窗口；grep 按子串找被压掉的细节（tool 输出/命令/路径）；at+offset+chars 分片读一条长消息（比如被剪掉的 tool 输出中间段）。每条会标出它在你当前视图里是 当前可见 / 已剪短 / 已被压缩或省略。",
    {
      type = "object",
      properties = {
        grep = { type = "string", description = "按子串找（整条记录：正文/命令/路径/工具名）" },
        from = { type = "integer", description = "从第几条开始（原始消息序号，1-based；默认 1）" },
        count = { type = "integer", description = "读几条（默认 12，最多 50）" },
        around = { type = "string", description = "以这条消息为中心：消息序号（写成数字）或消息 id / tool_call_id" },
        radius = { type = "integer", description = "around 的前后条数（默认 3）" },
        max_chars = { type = "integer", description = "每条正文最多显示多少字符（默认 1200）" },
        full = { type = "boolean", description = "true=尽量不截断（仍受总输出预算 24000 字符限制）" },
        at = { type = "integer", description = "只看第 N 条消息（配合 offset/chars 分片读）" },
        offset = { type = "integer", description = "与 at 连用：正文里从第几个字节开始（0-based，默认 0）" },
        chars = { type = "integer", description = "与 at 连用：读多少字节（默认 4000，最大 20000）" },
      },
    })
  if history then out[#out + 1] = history end

  return out
end

return M
