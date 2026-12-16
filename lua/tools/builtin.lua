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

  -- 派子任务：算好命令、起进程、立刻返回，用日志收结果。
  local delegate = from("delegate", "delegate",
    "把一个能独立说清的任务派给一个干净的子进程，立刻返回。它看不到这段对话，任务必须自带全部背景（路径、期望结果）。用 delegate_check 读进度。",
    {
      type = "object",
      properties = {
        task = { type = "string", description = "完整任务，自成一体" },
        cwd = { type = "string", description = "它在哪里跑" },
        packs = { type = "string", description = "它看得见哪些包：none / all / 逗号分隔（默认 none）" },
        model = { type = "string", description = "这个子代理用哪个模型（不给就跟全局设置一样；不会动 settings.json）" },
        session = { type = "string", description = "续在已有会话上" },
      },
      required = { "task" },
    })
  if delegate then out[#out + 1] = delegate end

  local check = from("delegate", "delegate_check",
    "读一个子任务的进度：是否结束、调了几次工具、它最后说了什么。",
    {
      type = "object",
      properties = {
        log = { type = "string", description = "delegate 返回的日志路径" },
        session = { type = "string", description = "或者给会话 id（会找对应日志）" },
        tail = { type = "integer", description = "只显示末尾多少字，默认 1200" },
      },
    })
  if check then out[#out + 1] = check end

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

  return out
end

return M
