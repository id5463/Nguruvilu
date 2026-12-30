-- 设置：磁盘上的那一份、被覆盖后的那一份，以及"改了要不要重开回合"。
--
-- # 为什么要分三层
--
-- 同一个键有四个出处：命令行、包、文件、内置默认。合并顺序写在 `LAYERS` 一处，
-- 调用方看不出差别，只有 `effective()` 知道谁赢了。分层而不是"load 时把四者
-- 拼成一个表再丢掉来源"，是因为 `write` 只能写文件那一层——如果把命令行值先
-- 焊进内存的表里，`write` 会把一个本次启动专用的覆盖值落盘，下次启动就变成了
-- 用户的设置。
--
-- # 为什么未知键必须原样留着
--
-- 旧版用 serde 的 `deny_unknown_fields`：一个手写的、包的、或者新版本写的键
-- 让整个文件解析失败，`load` 于是回落到默认值，下一次 `config set` 又把默认值
-- 写回去——一个错字赔掉 api_key、model、网络参数和 judge 凭据。所以这里不校验
-- 键名，`file` 就是解码出来的那张表本身，写回时未知键自然还在。
--
-- # 为什么写盘前要把文件再解析一遍
--
-- load 之后可能有人手改过文件。写盘是把整张表重新编码覆盖，覆盖一个已经坏掉
-- 的文件就是把用户还能手工修复的字节换成一份"看起来正常"的默认值。所以坏文件
-- 一律拒绝写入，错误里说清文件没动。
--
-- # 为什么区分 IMMEDIATE 和 DEFERRED
--
-- 回合一开头就把 tools / skill_mode / packs 冻结成快照交给循环（见 `agent`），
-- 回合中途换工具表会让已经发出去的工具调用对不上号。而 model、base_url 这些
-- 是每一步请求现读的，改了下一条就生效。`write` 的第二个返回值正是为了让调用
-- 方知道要不要 `agent.renew`，而不是由调用方背一份同样的名单。

local M = {}

-- 内置默认。`base_url` 故意是空串而不是某个端点：猜一个端点，在不服务该厂商的
-- 地区会回一个和"配置"毫无关系的 403，而空串报的是"没配"，那是可以照做的。
-- `max_output_tokens` / `context_window` 不设默认：不写就是不发给厂商，让服务端
-- 自己决定上限，比内核替它挑一个数字安全。
local DEFAULTS = {
  base_url = "",
  -- 这一轮走哪种协议：openai-completions / openai-responses / anthropic-messages / google-generative。
  -- 空 = 按模型名与厂商推断（route() 里那条规则）。
  api = "",
  -- 走哪个代理连网关。空 = 直连。旧内核就有这个键，v2 一直没读它。
  proxy = "",
  api_key = "",
  model = "deepseek-v4.1-flash",
  reasoning_effort = "",
  -- 提供方目录与默认路由（形状照 DSH：providers.<id>.{api,base_url,models}）
  providers = {},
  route = { provider = "", model = "" },
  -- 内核是否在最后一条 user 消息尾部自动注入 [当前时间]（莫斯科时间/本机时间）。
  -- false = 完全交给按需查询（time 包）；不影响系统时钟、日志时间戳与证书。
  inject_time = true,
  compact_percent = 75,
  compact_keep_recent = 8,
  -- 保留预算：0 = 按窗口的 35% 算（和"压力不大就不动手"同一个数）。
  compact_keep_tokens = 0,
  -- 一段摘要最多吃多少 token，超过分段做 map-reduce。
  compact_chunk_tokens = 30000,
  -- 少于几条不值得压：压完反而更长的情况真实存在。
  compact_min_summarize = 3,
  -- 摘要附录里保留多少条逐字事实。
  compact_max_facts = 40,
  -- token 估算系数：几个 ASCII 字符算一个 token、每条消息固定开销几个。
  -- 不同模型的 tokenizer 不一样，所以这是设置不是常量。
  estimate_ascii_per_token = 4,
  estimate_per_message = 4,
  -- 查不到模型时假设的窗口。
  fallback_context_window = 32768,
  -- 会话列表取多少条 / 打开会话时前后各取几条。
  session_list_count = 500,
  session_open_radius = 3,
  -- 下载与装包的超时（秒）。
  download_timeout_secs = 600,
  pack_copy_timeout_secs = 120,
  max_steps = 50,
  -- 子代理上限：深度（NGU_DEPTH 不超）、整轮最长秒数（NGU_SUBAGENT=1 时才计时）。
  -- 注意：内核契约没有 max_steps 停循环（预算属于包），所以这里没有步数上限。
  subagent_max_depth = 3,
  subagent_wall_secs = 900,
  tool_timeout_secs = 120,
  -- 流多久没数据算断线。旧默认 45 秒把所有"读完了没人告诉调用方"
  -- 的路径都变成了一次 45 秒的干等：两秒的答案要 47 秒。
  stream_idle_secs = 3,
  -- 请求失败（空等/断流/连接/429/5xx）自动重试几次：只在"一个字都没收到"时重试，
  -- 重试时空闲超时按 (base*(attempt+1)) 放大（30 → 60 → 120s）。0 = 不重试。
  llm_retry_times = 2,
  mcp_timeout_secs = 60,
  plugin_timeout_secs = 600,
  job_wait_secs = 30,
  tool_output = {
    enabled = true,
    -- 预剪枝阈值（窗口百分比）：v1 的三级阶梯——用到这个比例就先剪旧工具回显，
    -- 剪完回到摘要触发线以下就免掉一次摘要。0 = 只在摘要触发线才剪。默认 35。
    prune_at_percent = 35,
    head_chars = 4000,
    tail_chars = 1000,
    keep_recent = 8,
    keep_images = 2,
  },
  -- 读图（read_image 工具）：超过 image_compress_over_kb 的大图先自动压。
  image_auto_compress = true,
  image_compress_over_kb = 200,
  image_max_side = 1568,
  image_jpeg_quality = 80,
  packs = {},
  extra_body = {},
}

-- 这些改了下一步就用，写它们不需要任何后续动作。
local IMMEDIATE = { "model", "max_output_tokens", "base_url", "reasoning_effort", "api",
    "image_auto_compress", "image_compress_over_kb", "image_max_side", "image_jpeg_quality" }

-- 这些改了要 `agent.renew` 才生效（回合冻结）。
local DEFERRED = { "tools", "skill_mode", "packs" }

-- 最外层键 → 写完要不要重开回合。不在这里面的键（包的、新版本写的）不需要任何
-- 后续动作：内核既然没把它们冻进回合，就没有东西要重开。名单只此一份，调用方
-- 不该再抄一遍。
local AFTER_WRITE = {}
for _, key in ipairs(IMMEDIATE) do
  AFTER_WRITE[key] = "now"
end
for _, key in ipairs(DEFERRED) do
  AFTER_WRITE[key] = "deferred"
end

-- 磁盘那一层（解码出来的整张表，未知键在里面），以及两个更高的层。
-- home 单独存：`path()` 要在任何时候都能回答文件在哪，不是只在 load 之后。
local home
local file = {}
local from_packs = {}
local from_args = {}
-- 命令行（本进程）这一层：cli.main 的 settings_for 在每次启动回合前叠上来。
-- 不进 merge：它只影响 route()（provider/model/base_url/api_key），不落盘、不碰其它键。
local run_overrides = {}

-- 合并结果缓存。`read` 在每一步请求里都会被调到，每次重算全表纯属浪费；三个
-- 层只在 load / write 时变，所以失效点也只有这两处。
local resolved

--- 把 "a.b.c" 拆成段。
---
--- 空键和不带点的怪键在这里就拒绝：它们会在 `put` 里造出 "" 这样的字段，写进
--- 文件以后没人能再读回来。
local function split(key)
  if type(key) ~= "string" or key == "" then
    error("settings: 键必须是非空字符串", 3)
  end
  local parts = {}
  for part in key:gmatch("[^%.]+") do
    parts[#parts + 1] = part
  end
  if #parts == 0 then
    error(("settings: %q 不是一个键"):format(key), 3)
  end
  return parts
end

--- 深拷贝一张表。
---
--- 合并结果是交给调用方（还有 `context`、`llm`）的表，如果里面嵌着 DEFAULTS 的
--- `tool_output` 或 `packs` 本体，任何一处改动都会永久污染这个进程的默认值。
local function copy(value)
  if type(value) ~= "table" then return value end
  local out = {}
  for k, v in pairs(value) do
    out[k] = copy(v)
  end
  return out
end

--- 把 source 叠到 target 上，高的赢，表递归合并。
---
--- 递归而不是整块替换，是因为 `tool_output.head_chars` 这种"只想改一个子项"的
--- 写法必须能只改那一个；而数组（纯数字键）整块替换，因为按位置合并两个列表
--- 得到的既不是其中任何一个。
local function overlay(target, source)
  for k, v in pairs(source) do
    if type(v) == "table" and type(target[k]) == "table" then
      overlay(target[k], v)
    else
      target[k] = copy(v)
    end
  end
end

-- 一个路径段落到键上。纯数字段先按键查，查不到再当数组下标：JSON 里
-- `{"nested": [1,2,3]}` 和 `{"nested": {"1": ...}}` 在 Lua 里是两种表，而设置
-- 文件里两种都会出现（数组从包里来，数字键从手写来）。只认数字会让
-- `a.nested.1` 这种最自然的写法读不到。
local function field(node, part)
  local value = node[part]
  if value ~= nil then
    return value
  end
  local index = tonumber(part)
  if index and index == math.floor(index) then
    return node[index]
  end
end

--- 沿点路径取值，取不到就是 nil。
local function at(table_, parts)
  local node = table_
  for _, part in ipairs(parts) do
    if type(node) ~= "table" then return nil end
    node = field(node, part)
  end
  return node
end

--- 沿点路径写值，中间的层不存在就建出来。
---
--- 中间层已经是标量时报错而不是覆盖它：`{"model": "x"}` 上写 `model.temperature`
--- 只有两种解释——把模型名毁掉，或者说明用户写错了键。后者才是真的。
local function put(table_, parts, value)
  local node = table_
  for index = 1, #parts - 1 do
    local part = parts[index]
    if node[part] == nil then
      node[part] = {}
    elseif type(node[part]) ~= "table" then
      error(("settings: %q 已经是 %s，不能当作一张表往下写")
        :format(table.concat(parts, ".", 1, index), type(node[part])), 3)
    end
    node = node[part]
  end
  -- nil 表示删掉这个键：调用方要"恢复默认"时，写 nil 比写默认值更诚实——
  -- 文件里没有这个键，厂商或下一版改默认值时它还能跟着变。
  node[parts[#parts]] = value
end

--- 设置文件在哪。
---
--- 用 `/` 拼而不是反斜杠：Windows 的文件 API 两种都收，而 `/` 在日志、错误
--- 信息和非 Windows 平台上都原样可读。
function M.path()
  local base = home or (host and host.home)
  if type(base) ~= "string" or base == "" then
    error("settings.path: 没有 home 目录，先调 settings.load(home)", 2)
  end
  return base .. "/settings.json"
end

--- 解析一段设置文本，只收顶层是对象的那种。
---
--- 顶层的 `[1,2]`、`"x"`、`42` 都是合法 JSON 却不是设置，收进来的后果是
--- `write` 往一张数组形状的表上挂键，编码回去变成一个谁都没见过的文件。所以
--- 这里就拒掉，"顶层不是对象"这个说法和报错文案一致。
---
--- 判据看**第一个非空白字节是不是 `{`**，而不是 `decoded[1] ~= nil`：空数组 `[]`
--- 解码出来是一张 `#==0` 的表，`decoded[1]` 是 nil，于是"顶层是数组"这条检查对
--- `[]` 放行 —— 而它带着数组标记，后面一次 write 会把整份设置编码回 `[]`（实测）。
local function parse(text)
  local body = tostring(text or ""):gsub("^\239\187\191", "")
  -- **必须 pcall**：宿主的 json_decode 出错时是 error()（还带整段栈回溯），不是
  -- 返回 nil, err。直接调的话下面那句 `if not decoded` 永远走不到 —— 用户拿到的
  -- 是 `runtime error: EOF while parsing…` 加一串 Lua 栈，看不出是哪个文件、哪一行。
  local called, decoded, err = pcall(host.json_decode, body)
  if not called then
    -- pcall 的第一个返回值就是错误文本本身（含栈回溯），只要第一行。
    local first = tostring(decoded):match("^(.-)\n")
    return nil, first or tostring(decoded)
  end
  if type(decoded) ~= "table" then return nil, err or "顶层不是对象" end
  -- 空数组 `[]` 解出来也是一张 #==0 的表：判形状看第一个非空白字节，不看 `decoded[1]`
  -- （后者对 `[]` 是 nil，于是"顶层是数组"这条检查对它放行 —— 而它带着宿主的数组
  -- 标记，后面一次 write 会把整份设置编码回 `[]`，实测）。
  if not body:match("^%s*{") then
    return nil, "顶层是 " .. (body:match("^%s*(%S)") or "?")
      .. "，设置文件必须是一个 JSON 对象（最外层是 { }）"
  end
  return decoded
end

-- 解码器的原话是英文、而且只说"某行某列"。用户要能一眼看出**是哪个文件、哪一行、
-- 怎么救** —— 真正贵的不是报错，是用户以为改不了于是删掉重写（那会赔掉 api_key、
-- model、网络参数）。所以这里把最常见的几种翻成人话，并明说"文件原样没动"。
local KINDS = {
  { "EOF while parsing", "文件在这里就断了（多半是最后一个括号或引号没写完，或者写盘时被中断）" },
  { "expected value", "这里需要一个值（多了一个逗号，或该写值的地方空着）" },
  { "key must be a string", "对象的键必须是带引号的字符串" },
  { "trailing comma", "多了一个尾逗号" },
  { "expected `:`", "键后面缺冒号" },
  { "expected `,`", "两个键之间缺逗号" },
  { "trailing characters", "JSON 结束了后面还有多余内容" },
  { "control character", "字符串里有没转义的控制字符（比如真换行）" },
  { "invalid type", "值类型不对" },
  { "invalid escape", "字符串里的反斜杠转义写得不对（\\ 要写成 \\\\）" },
}

--- 一行看不懂的 JSON 错误 → 一段能照着改的说明。返回多行字符串。
local function explain(path, why, kind)
  local raw = tostring(why or "")
  local line = raw:match("at line (%d+)")
  local column = raw:match("at line %d+ column (%d+)")
  local lines = { ("%s：%s"):format(kind or "设置文件不是合法的 JSON", path) }
  if line then
    lines[#lines + 1] = ("  位置：第 %s 行%s"):format(line, column and (" 第 " .. column .. " 列") or "")
  end
  for _, row in ipairs(KINDS) do
    if raw:find(row[1], 1, true) then
      lines[#lines + 1] = "  看起来：" .. row[2]
      break
    end
  end
  lines[#lines + 1] = "  原话：" .. raw
  lines[#lines + 1] = "  文件原样没动（内核没有覆盖它，也没有清空它）。"
  lines[#lines + 1] = "  怎么救：改好上面那一处；或者把它改名成 settings.json.bak，内核会按默认值起来，"
  lines[#lines + 1] = "          改好之后再改回来（改回来还能用，键一个都没丢）。"
  return table.concat(lines, "\n")
end

--- 把一个设置文件的错误翻译成人话（给 pcall 了 `load` 的调用方用）。
---
--- `load` 抛的错已经带了这些内容，但调用方（doctor/routes/config）要把它和别的
--- 自检项一起印，所以这里另出一个入口：以后改了文案只有一处要改。
function M.explain(path, why)
  return explain(path or M.path(), why)
end

-- 这些键的**最小值**，低于它的值在读侧回落默认（不猜用户想说的是几）。
--
-- 为什么夹在读侧而不是只在写侧拦：文件可以是手改的、别的进程/旧版本写的 ——
-- 写侧校验只挡得住界面那一条路。而消费方拿它们当除数和加数：`estimate_ascii_per_token`
-- 写 0 时 `math.ceil(#text / 0)` 得 `inf`（实测 estimate.text("abcdefgh") = inf，
-- total 成 inf 之后压缩门每轮都"超阈值"、摘要后又永远 after>=before 拒绝应用），
-- 写 -4 得负数（-2）；`estimate_per_message` 是加数，负数等于替模型减 token。
-- 这里回落之后任何读者都拿到默认值，但**盘上那份一个字不动**（`settings.write`
-- 是覆盖式写盘，为了"修正"一个坏数字去静默改写用户的文件，比让它按默认值算更糟）。
local MIN_VALUE = {
  -- 除数：`<= 0` 会算出 inf（0）或负数（-4）。**只拒 0 及以下** —— 0.5 是"每个
  -- ASCII 字符算 2 token"，估高一点是允许的用法（实测 0.5 → 16）。
  estimate_ascii_per_token = { min = 0, strict = true },
  estimate_per_message = { min = 0 },  -- 每条消息的固定开销，不能是负的
}

-- 这次合并里被回落掉的键（doctor 要能说出来 —— 否则"我在文件里写了 0、界面
-- 上却按 4 算"完全看不见，用户只会以为设置没存进去）。
local sanitized_notes = {}

--- 这个值在范围外吗。返回 true（越界）| false。给读侧(merge)和写侧(write)共用
--- 一份判据 —— 两处标准不一样的话，"界面存得进去、读出来却被回落"就没人能解释。
local function out_of_range(rule, value)
  local number = tonumber(value)
  -- NaN / inf / -inf 都算越界：JSON 里没有 NaN，但 Lua 侧的覆盖层（包/命令行）
  -- 能有；`math.huge` 会让 `#text / inf` 得 0（估算永远为 0，同样卡死压缩门）。
  if not number or number ~= number or number == math.huge or number == -math.huge then
    return true
  end
  if rule.strict then return number <= rule.min end
  return number < rule.min
end

local function sanitize(out)
  for key, rule in pairs(MIN_VALUE) do
    local value = out[key]
    if value == nil then
      sanitized_notes[key] = nil
    elseif out_of_range(rule, value) then
      out[key] = DEFAULTS[key]
      sanitized_notes[key] = { got = tostring(value), used = tostring(DEFAULTS[key]) }
    else
      out[key] = tonumber(value)
      sanitized_notes[key] = nil
    end
  end
end

--- 这次合并里哪些键因为取值不合法被回落成了默认值。{} = 没有。
function M.sanitized()
  local out = {}
  for key, note in pairs(sanitized_notes) do out[key] = note end
  return out
end

-- 按 LOW → HIGH 的顺序叠出合并结果。优先级只写在这一行里：改了顺序就是改了
-- "谁说了算"，而没有任何一处调用点需要跟着改。
local function merge()
  if not resolved then
    local out = {}
    for _, layer in ipairs({ DEFAULTS, file, from_packs, from_args }) do
      overlay(out, layer)
    end
    sanitize(out)
    resolved = out
  end
  return resolved
end

--- 三层合并后的设置（副本，改它不影响内核）。
---
--- 给的是副本：调用方拿到的是"这一刻的配置"，不是内核状态的把手。让它改回来
--- 会影响下一次请求而写盘完全不知情，那种改动没人查得到。
--- 默认值的一份拷贝。界面拿它显示"默认是几"，也拿它决定一个键是数字还是字符串。
function M.defaults()
  return copy(DEFAULTS)
end

function M.effective()
  return copy(merge())
end

--- 生效中的值。`"a.b.c"` → value；没有就是 nil。
---
--- 读的是合并后的值而不是文件里的值：调用方要的是"现在到底用哪个"，把它逼去
--- 自己再合并一遍，就是让每个模块都抄一份优先级。
function M.read(key)
  local parts = split(key)
  return at(merge(), parts)
end

--- 凭据：单独一个文件（0600），不跟 settings.json 混在一起。
---
--- 为什么要分开：settings.json 用户会复制、会贴到别处、会被界面整份读出来，
--- 密钥躺在里面就等于跟着一起流动。凭据文件只有一个职责 —— 存 key。
function M.credentials_path()
  return (home or (host and host.home) or ".") .. "/credentials.json"
end

--- 读凭据表。文件不在就是空表（第一次运行）。
function M.credentials()
  local text = host.fs.read(M.credentials_path())
  if type(text) ~= "string" then return {} end
  local ok, decoded = pcall(host.json_decode, text:gsub("^\239\187\191", ""))
  if not ok or type(decoded) ~= "table" then return {} end
  return decoded
end

--- 写一个提供方的 key。Unix 下落盘用 0600：同机别的用户不该读到它。
function M.set_credential(provider, key)
  if type(provider) ~= "string" or provider == "" then return nil, "提供方名不对" end
  local all = M.credentials()
  all[provider] = key
  -- 第一次运行（home 目录还不存在）：`host.fs.write` 只建临时文件、不建父目录，
  -- 直接写会得到 `creating the temp file: 系统找不到指定的路径（os error 3）`。
  -- 界面上「存 key」是推荐做法，而全新 home 上点它必然失败 —— 这里和 write()
  -- 一样先 mkdirp。没有这一步的实测表现是"已设置"永远不出现、而错误读起来像
  -- 磁盘坏了。
  local dir = M.credentials_path():match("^(.*)[/\\][^/\\]+$")
  if dir then
    local made, mkdir_err = host.fs.mkdirp(dir)
    if not made then
      return nil, ("set_credential: 建不了目录 %s：%s"):format(dir, tostring(mkdir_err))
    end
  end
  -- 同理 pcall：里面是用户从界面敲进来的 key（可以是中文、也可以是别的怪字符）。
  local ok_enc, text = pcall(host.json_encode, all)
  if not ok_enc or type(text) ~= "string" then
    return nil, ("set_credential: 编不了凭据表（%s）"):format(
      tostring(text):match("^(.-)\n") or tostring(text))
  end
  local wrote, err = host.fs.write(M.credentials_path(), text)
  if not wrote then return nil, err end
  if type(host.fs.chmod) == "function" then pcall(host.fs.chmod, M.credentials_path(), "600") end
  return true
end

--- 某个会话自己的设置覆盖（sessions/<id>/settings.json）。没有就是空表。
--- `sessions/<id>/settings.json` 的路径。id 拼进路径前要拦分隔符和 `..`：
--- 调用方会拿会话名/短号（子代理的 `name`、命令行的 `--session`）来拼，
--- 不拦就成了"读任意目录的 settings.json"。拒绝时返回 nil，调用方当"没有覆盖"。
local function session_settings_path(session)
  if type(session) ~= "string" or session == "" then return nil end
  if session:find("[/\\]") or session:find("%.%.") then return nil end
  return (home or ".") .. "/sessions/" .. session .. "/settings.json"
end

function M.session_overlay(session)
  local path = session_settings_path(session)
  if path == nil then return {} end
  local text = host.fs.read(path)
  if type(text) ~= "string" then return {} end
  local ok, decoded = pcall(host.json_decode, text:gsub("^\239\187\191", ""))
  if not ok or type(decoded) ~= "table" then return {} end
  return decoded
end

--- 命令行层覆盖（本进程级，只读 route 用）。传 {} 清空。
---
--- 优先级：命令行（这里） > 会话覆盖 > 全局 route > providers[provider] > 遗留平铺。
--- `--provider` / `--model` / `--base-url` / `--api-key` 就是靠这一层压过设置文件的；
--- 以前 --provider 只被解析、没人读，--model 还会被 route.model 盖掉。
function M.run_overrides(tbl)
  run_overrides = type(tbl) == "table" and tbl or {}
  return M.route(nil)
end

--- 这一轮到底用哪个 provider / 模型 / 地址 / 密钥。
---
--- # 优先级（从高到低）——这里只写一份，别处不许再抄
---
---   1. 会话自己的覆盖    sessions/<id>/settings.json 的 route 或 model
---   2. 全局的 route       settings.json 的 route = { provider, model }
---   3. 该 provider 的声明 settings.json 的 providers[provider]（base_url / api）
---   4. 密钥              凭证文件 credentials.json → 环境变量（只兜底，不覆盖）
---   5. 遗留的平铺键       model / base_url / api_key（老配置照旧能跑）
---
--- v1 的做法是"环境变量盖掉一切"——那是 bug：服务器上设一个 NGU_API_KEY 就把
--- 每个对话自己点名的 API 全盖了。这里环境变量只在**没人指定 key** 时兜底。
function M.route(session)
  local merged = merge()
  local env = type(host.env) == "function" and host.env or function() return nil end

  -- 1. 会话覆盖
  local from_session = {}
  local overlay_path = session_settings_path(session)
  if overlay_path ~= nil then
    local text = host.fs.read(overlay_path)
    if type(text) == "string" then
      local ok, decoded = pcall(host.json_decode, text:gsub("^\239\187\191", ""))
      if ok and type(decoded) == "table" then from_session = decoded end
    end
  end

  local route = type(from_session.route) == "table" and from_session.route
    or (type(merged.route) == "table" and merged.route)
    or {}

  local provider_name = (type(run_overrides.provider) == "string" and run_overrides.provider ~= "" and run_overrides.provider)
    or (type(route.provider) == "string" and route.provider or "")
  local providers = type(merged.providers) == "table" and merged.providers or {}
  local provider = provider_name ~= "" and type(providers[provider_name]) == "table"
    and providers[provider_name] or nil

  -- 内置厂商声明（llm/providers.lua）：界面上「用这家」只写 route.provider，
  -- 地址和协议从声明里回退 —— 不用把 base_url/api 抄一份进 settings.providers。
  local declaration = nil
  if provider_name ~= "" then
    local identity = package.loaded["llm.providers"]
      or (pcall(require, "llm.providers") and package.loaded["llm.providers"]) or nil
    if type(identity) == "table" and type(identity.get) == "function" then
      local okd, row = pcall(identity.get, provider_name)
      if okd and type(row) == "table" then declaration = row end
    end
  end

  -- 模型：命令行 > 会话 > 全局 route > 遗留平铺键
  local model = (type(run_overrides.model) == "string" and run_overrides.model ~= "" and run_overrides.model)
    or (type(from_session.model) == "string" and from_session.model ~= "" and from_session.model)
    or (type(route.model) == "string" and route.model ~= "" and route.model)
    or (type(merged.model) == "string" and merged.model ~= "" and merged.model)
    or nil

  -- 地址：命令行 > 提供方声明 > 内置厂商声明 > 会话/全局的 base_url
  local base_url = (type(run_overrides.base_url) == "string" and run_overrides.base_url ~= "" and run_overrides.base_url)
    or (provider and type(provider.base_url) == "string" and provider.base_url ~= "" and provider.base_url)
    or (declaration and type(declaration.base_url) == "string" and declaration.base_url ~= "" and declaration.base_url)
    or (type(from_session.base_url) == "string" and from_session.base_url ~= "" and from_session.base_url)
    or (type(merged.base_url) == "string" and merged.base_url ~= "" and merged.base_url)
    or nil

  -- 密钥：凭据文件按 provider 取 → 遗留平铺键 → 环境变量兜底
  local creds = M.credentials()
  local key = nil
  local key_from = nil
  -- 选了某家之后，平铺的 api_key 不再顶替：那把 key 只认 legacy 网关，拿去打官方是 401。
  local legacy = provider_name == "" or provider_name == "legacy"
  if type(run_overrides.api_key) == "string" and run_overrides.api_key ~= "" then
    key, key_from = run_overrides.api_key, "cli"
  elseif provider_name ~= "" and type(creds[provider_name]) == "string" and creds[provider_name] ~= "" then
    key, key_from = creds[provider_name], "credentials:" .. provider_name
  elseif legacy and type(merged.api_key) == "string" and merged.api_key ~= "" then
    key, key_from = merged.api_key, "settings"
  else
    -- 环境变量只兜底：没人指定过 key 时才算数。
    local from_env = nil
    if not legacy then
      from_env = env("NGU_" .. provider_name:upper():gsub("[^%w]", "_") .. "_API_KEY")
      if (from_env == nil or from_env == "") and declaration and type(declaration.env_keys) == "table" then
        for _, envname in ipairs(declaration.env_keys) do
          local value = env(envname)
          if type(value) == "string" and value ~= "" then from_env = value break end
        end
      end
    else
      from_env = env("NGU_API_KEY") or env("OPENAI_API_KEY")
    end
    if type(from_env) == "string" and from_env ~= "" then key, key_from = from_env, "env" end
  end

  -- 协议：命令行 > 会话覆盖 > 全局 route > provider 声明 > 按模型名猜 > 默认 openai-completions。
  local api = (type(run_overrides.api) == "string" and run_overrides.api ~= "" and run_overrides.api)
    or (type(from_session.api) == "string" and from_session.api ~= "" and from_session.api)
    or (type(route.api) == "string" and route.api ~= "" and route.api)
    or (type(merged.api) == "string" and merged.api ~= "" and merged.api)
    or (provider and type(provider.api) == "string" and provider.api ~= "" and provider.api)
    or (declaration and type(declaration.api) == "string" and declaration.api ~= "" and declaration.api)
    or nil
  -- 没明说就看 `/models` 缓存里这个模型吃哪种协议（`supported_endpoints`）。
  --
  -- 网关（commandcode）把每个模型能吃哪条端点写在自己清单里，而且和名字不全对应：
  -- 实测 claude-sonnet-5 只有 `/messages`（Anthropic 形状），gpt-6 只有
  -- `/chat/completions` + `/responses`，deepseek/Kimi 三条都吃。只按模型名猜会把这
  -- 些 claude 模型拿去打 `/chat/completions` → 404/400；清单是现成的、比名字准。
  -- 只在缓存里**真有这个模型**时采用；没有就退回按名字猜。
  if api == nil and type(model) == "string" and model ~= "" then
    local catalog = package.loaded["llm.catalog"]
      or (pcall(require, "llm.catalog") and package.loaded["llm.catalog"]) or nil
    if type(catalog) == "table" and type(catalog.api_for) == "function" then
      local okc, found = pcall(catalog.api_for, home or ".", base_url, model)
      if okc and type(found) == "string" and found ~= "" then api = found end
    end
  end
  if api == nil and type(model) == "string" and model ~= "" then
    local lower = model:lower()
    if lower:match("^claude") or lower:match("/claude") then
      api = "anthropic-messages"
    elseif lower:match("^gemini") or lower:match("/gemini") then
      api = "google-generative"
    end
  end
  if api == nil then api = "openai-completions" end

  return {
    api = api,
    provider = provider_name ~= "" and provider_name or "legacy",
    model = model,
    base_url = base_url,
    key = key,
    key_from = key_from,
    per_session = type(from_session.route) == "table" or type(from_session.model) == "string",
  }
end

--- 读盘。返回合并后的设置。
---
--- `options.args` 是命令行给的覆盖，`options.packs` 是包提供的；两者都不落盘。
--- 文件不存在是"第一次运行"，不是错误；文件存在但解析不了是错误——因为调用方
--- 往往紧接着就要写，而拿默认值去写会把用户能救回来的文件毁掉。
function M.load(home_dir, options)
  home = home_dir or (host and host.home)
  if type(home) ~= "string" or home == "" then
    error("settings.load: 需要 home 目录", 2)
  end

  -- 先把盘上那份解析出来，成功了才替换内存里的状态。先清空再读的写法会让一次
  -- 失败的 load 留下"文件层是空的、合并结果还是旧的"的半截状态——下一次 write
  -- 就会用空表把文件压平。
  local path = M.path()
  local loaded = {}
  local text, read_err = host.fs.read(path)
  if text then
    local decoded, decode_err = parse(text)
    if not decoded then
      -- 报的是**一段能照着改的话**，不是一个英文栈：调用方（doctor/routes/config）
      -- 都是直接把它印给用户的。`%s` 不在了，因为 path 已经在 explain 里。
      error(explain(path, decode_err), 2)
    end
    loaded = decoded
  elseif host.fs.exists(path) then
    -- 有文件却读不出来是权限或句柄问题，不是第一次运行。悄悄当空的处理方式会
    -- 让下一次 write 用一份空表覆盖它。
    error(("settings.load: 读不了 %s：%s（file 还在，没有被清空；查一下权限/占用）")
      :format(path, tostring(read_err)), 2)
  end

  file = loaded
  options = options or {}
  from_packs = options.packs or {}
  from_args = options.args or {}
  resolved = nil
  return M.effective()
end

--- 写盘 + 更新内存。`true` 立刻生效，`true, "deferred"` 需要 `agent.renew`。
---
--- 只写文件那一层：命令行和包给的覆盖还在内存里压着，落盘会让它们变成用户的
--- 永久设置。`value == nil` 是删键，不是写一个 null。
function M.write(key, value)
  local parts = split(key)
  local path = M.path()

  -- 写之前先确认盘上那份还是能解析的。这是 load 里那条"坏了就报错"的兜底：
  -- 调用方忽略了 load 的错误（或根本没 load）时，仍然不可能把文件压平。
  if host.fs.exists(path) then
    local text, read_err = host.fs.read(path)
    if not text then
      return nil, ("settings.write: 读不了 %s：%s"):format(path, tostring(read_err))
    end
    if not parse(text) then
      return nil, ("settings.write: %s 不是合法设置，拒绝覆盖（文件一个字没改）")
        :format(path)
    end
  end

  -- 没 load 过就写 = 用一个空表覆盖整份文件。
  --
  -- 这不是假想：设置页那条路先写过一次，进程里 settings 模块还没 load，
  -- 于是 26 个键的文件被压成了 2 个键。文件还在、JSON 也合法，只是内容没了 ——
  -- 而那种损失当场看不出来（doctor 会说"文件存在、能解析"）。
  if host.fs.exists(path) and next(file) == nil then
    local body = host.fs.read(path)
    if type(body) == "string" and body:find("%S") then
      return nil, ("settings.write: 内存里没有设置（没 load 过），拒绝用它覆盖 %s"):format(path)
    end
  end

  -- 范围校验：MIN_VALUE 里的键写进范围外就是写错了 —— 拒绝比"存进去了但算出来
  -- 是 inf / 负数"好。放在写盘之前，所以一个字节都不会动。
  local rule = MIN_VALUE[key]
  if rule ~= nil and value ~= nil and out_of_range(rule, value) then
    return nil, ("settings.write: %s 必须是%s %s 的数（收到 %s）；这次一个字都没写"):format(
      key, rule.strict and "大于" or "不小于", tostring(rule.min), tostring(value))
  end

  -- 先改副本：编码失败时内存里的设置必须还是上一份，否则"写失败"会变成
  -- "内存和磁盘不一致"，那种状态没人能推理。
  local draft = copy(file)
  local put_ok, put_err = pcall(put, draft, parts, value)
  if not put_ok then
    return nil, tostring(put_err)
  end

  -- **必须 pcall**：宿主 json_encode 遇到非法 UTF-8（文件里被外面写坏的字节）是
  -- **抛错**而不是返回 nil —— 裸调时那句 `if not encoded` 永远走不到，用户拿到的
  -- 是一串栈回溯，看不出是哪个文件、哪一次保存。
  -- pcall 的两个返回值：成功时它把 json_encode 的结果原样带出来，失败时第二个值
  -- 就是错误文本（没有第三个值 —— 别把错误当一个独立的第三个返回值接）。
  local encoded_ok, encoded = pcall(host.json_encode, draft)
  if not encoded_ok or type(encoded) ~= "string" then
    local why = tostring(encoded):match("^(.-)\n") or tostring(encoded)
    return nil, ("settings.write: 编码失败（%s）"):format(why)
  end

  local dir = path:match("^(.*)[/\\][^/\\]+$")
  if dir then
    local made, mkdir_err = host.fs.mkdirp(dir)
    if not made then
      return nil, ("settings.write: 建不了目录 %s：%s"):format(dir, tostring(mkdir_err))
    end
  end

  -- host.fs.write 是原子的（临时文件 + rename），所以这里不做第二套原子写。
  local wrote, write_err = host.fs.write(path, encoded .. "\n")
  if not wrote then
    return nil, ("settings.write: 写不了 %s：%s"):format(path, tostring(write_err))
  end

  file = draft
  resolved = nil

  -- 只按最外层键判断：`packs.judge` 属于 packs，它和 `packs` 一样要重开回合。
  if AFTER_WRITE[parts[1]] == "deferred" then
    return true, "deferred"
  end
  -- 立刻生效的键和内核不认识的键（包的、新版本写的）都返回裸 `true`：没有东西
  -- 被冻进回合，就没有东西要重开。报成 deferred 会让每个包的自定义设置在无关
  -- 的回合里被白重开一次。
  return true
end

return M
