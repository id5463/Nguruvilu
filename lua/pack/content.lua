-- 应用包携带的内容：清单点名的那几个文件 → 调用方要装的那几份。
--
-- # 为什么读出来就返回，不在这里装
--
-- 人格进 context、路由进 llm、外观进 ui、规则进 context，每一处都还有别的来源要
-- 叠上去（命令行、用户设置、别的包）。在这里直接改全局状态，就等于让读目录的顺序
-- 决定谁赢，而那个顺序只是文件系统给的。
--
-- # 为什么读不到、写错了都抛错
--
-- 清单点了名却读不到，多半是作者写错了文件名；写完装上一切看着正常，只是模型不像
-- 那个包了，要等到对话里察觉语气不对才发现。同理，一个读不出来的上限或一条没有
-- 正文的规则，重试多少次都一样，越早炸掉离写错的地方越近。抛错而不是返回 nil,
-- 是因为一个装了一半的包比一个没装的包难查得多。
--
-- # 为什么键名要转成 snake_case
--
-- 清单是 camelCase，内核是 snake_case，包里两种拼法都出现过。逐字段写两遍迟早漏
-- 一个，而漏掉的那个字段会静默消失。

local M = {}

-- 这几处的键是别人的方言：元素 id、CSS 变量名、请求塑形字段。改名就等于改它们的含义。
local VERBATIM = { strings = true, tokens = true, extra_body = true, headers = true, env = true }
local SCALE = { k = 1024, m = 1024 * 1024, g = 1024 * 1024 * 1024 }
-- 缺省值写在声明处：一条规则少了哪个布尔字段，答案不该由读的人各猜一遍。
local FLAGS = { constant = false, ignore_budget = false, recursive = true, enabled = true }

local function slash(path) return (path:gsub("\\", "/")) end
local function trim(text) return (tostring(text or ""):gsub("^%s+", ""):gsub("%s+$", "")) end
local function list_of(value) return type(value) == "table" and value or {} end
local function is_text(value) return type(value) == "string" and value:match("%S") ~= nil end
local function is_bool(value) return type(value) == "boolean" end
local function no(msg) error(msg, 0) end

local function first(ok, ...)
  for index = 1, select("#", ...) do
    local value = select(index, ...)
    if ok(value) then return value end
  end
end

local function snake(key)
  return (key:gsub("%u", function(letter) return "_" .. letter:lower() end))
end

local function normalize(value)
  if type(value) ~= "table" then return value end
  local out = {}
  for key, field in pairs(value) do
    out[type(key) == "string" and not VERBATIM[key] and snake(key) or key] = normalize(field)
  end
  return out
end

-- 包作者按人话写上限（`8K`），请求要的是数字：两种写法必须落到同一个数。
local function size(raw)
  if type(raw) == "number" then return math.floor(raw) end
  local digits, suffix = tostring(raw):gsub("[%s_]", ""):match("^(%d+%.?%d*)(%a?)$")
  local value, scale = tonumber(digits), suffix == "" and 1 or SCALE[suffix:lower()]
  if not value or not scale then
    no(("看不出是多大：%q（写成 128K / 1M / 200000）"):format(tostring(raw)))
  end
  return math.floor(value * scale + 0.5)
end

local function percent(value)
  return math.max(0, math.min(100, math.floor(value)))
end

-- 清单里内容字段是路径；`pack.manifest` 会包成 `{path, ...}`，手写的清单是裸串。
local function file_of(root, ref, what)
  local path = trim(type(ref) == "table" and first(is_text, ref.path, ref.file) or ref)
  if path == "" then no(("%s：清单点了这个字段却没写路径"):format(what)) end
  if not path:match("^/") and not path:match("^%a:[/\\]") then path = root .. "/" .. slash(path) end
  local body, err = host.fs.read(path)
  if not body then no(("%s：读不了 %s：%s"):format(what, path, tostring(err))) end
  -- 带 BOM 的文件 JSON 解码器不认，一个字节就能让整份内容读不了。
  return (body:gsub("^\239\187\191", ""))
end

-- 新宿主还没挂 host.json_decode，缺了要说清是这一步的缺口，不能当成"包里没内容"。
local function json_of(root, ref, what, deps)
  local decode = deps.decode or host.json_decode
  if type(decode) ~= "function" then
    no(("%s：宿主没接上 host.json_decode，也没从 deps.decode 传进来"):format(what))
  end
  local value, err = decode(file_of(root, ref, what))
  if type(value) ~= "table" or value[1] ~= nil then
    no(("%s 不是 JSON 对象：%s"):format(what, tostring(err)))
  end
  return value
end

-- 人格是 markdown 正文。全空白等于没带：占掉那唯一的人格槽位比不装更糟。
local function persona_of(root, ref)
  local body = file_of(root, ref, "soul.md")
  return body:match("%S") and trim(body) or nil
end

local function env_of(name, deps)
  local get = deps.env or (type(host.env) == "function" and host.env) or os.getenv
  local value = get and get(name)
  return type(value) == "string" and value ~= "" and value or nil
end

local function routes_of(root, ref, deps)
  local out = normalize(json_of(root, ref, "models.json", deps))
  if out.max_output_tokens then out.max_output_tokens = size(out.max_output_tokens) end
  -- 包里只有变量的名字；值的来源是这台机器，所以没设就不带 key 出来。
  out.api_key = out.api_key_env and env_of(out.api_key_env, deps) or nil
  return out
end

local function context_of(root, ref, deps)
  local out = normalize(json_of(root, ref, "context.json", deps))
  if out.window or out.context_window then out.window = size(out.window or out.context_window) end
  if out.compact_percent then out.compact_percent = percent(out.compact_percent) end
  -- 保留 0 条等于把压缩写成"什么都不留"，那不是作者想要的。
  if out.compact_keep_recent then
    out.compact_keep_recent = math.max(1, math.floor(out.compact_keep_recent))
  end
  return out
end

local function look_of(root, ref, deps)
  local raw = json_of(root, ref, "look.json", deps)
  local out = normalize(raw)

  -- hooks 里写的是文件名不是脚本：脚本塞进 JSON 字符串既读不了也改不了。
  out.hooks = {}
  for point, script in pairs(type(raw.hooks) == "table" and raw.hooks or {}) do
    out.hooks[point] = file_of(root, script, "look.json 的 hook " .. tostring(point))
  end

  local named = {}
  for _, theme in ipairs(list_of(out.themes)) do named[theme.name] = true end
  -- 主题是变体不是层。指名的不在文件里就报错：退回第一个是另一个主题，看着像生效了。
  if out.active_theme and not named[out.active_theme] then
    no(("look.json 的 activeTheme 写了 %q，但 themes 里没有这个主题"):format(out.active_theme))
  end
  out.active_theme = out.active_theme or (list_of(out.themes)[1] or {}).name
  return out
end

-- 一条没有正文的规则注入不了任何东西，留着只会去抢预算名额。
local function injection_entry(raw, index)
  if type(raw) ~= "table" or not is_text(raw.content) then return nil end
  local entry = normalize(raw)
  local declared = list_of(entry.triggers)
  entry.triggers = {}
  for _, trigger in ipairs(declared) do
    if is_text(trigger) then entry.triggers[#entry.triggers + 1] = trigger end
  end
  entry.id = is_text(entry.id) and entry.id or ("rule-" .. index)
  entry.position = entry.position or "prefix"
  for flag, fallback in pairs(FLAGS) do
    entry[flag] = first(is_bool, entry[flag])
    if entry[flag] == nil then entry[flag] = fallback end
  end
  return entry
end

local function injections_of(root, ref, deps)
  local raw = json_of(root, ref, "injections.json", deps)
  local out = normalize(raw)
  if out.budget_percent then out.budget_percent = percent(out.budget_percent) end
  out.entries = {}
  for index, entry in ipairs(list_of(raw.entries)) do
    local normalized = injection_entry(entry, index)
    if normalized then out.entries[#out.entries + 1] = normalized end
  end
  return out
end

local function mcp_of(root, ref, deps)
  local raw = json_of(root, ref, "mcp.json", deps)
  local out = normalize(raw)
  out.servers = {}
  for index, server in ipairs(list_of(raw.servers)) do
    -- 没有 id 就没法引用它的工具，装上去只是一个起不来的进程。
    if type(server) ~= "table" or not is_text(server.id) then
      no(("mcp.json 第 %d 个服务器没有 id"):format(index))
    end
    out.servers[#out.servers + 1] = normalize(server)
  end
  return out
end

-- 清单字段 → 返回值的哪个键 → 怎么读。这里是唯一知道一个包能有几个内容文件的地方。
local SECTIONS = {
  { "soul", "persona", persona_of }, { "models", "routes", routes_of },
  { "context", "context", context_of }, { "look", "look", look_of },
  { "injections", "injections", injections_of }, { "mcp", "mcp", mcp_of },
}

-- 清单本身不带目录，所以目录必须另给：`opts.dir`，或清单上已有的 dir/root/path。
-- 只从 `package.loaded` 取兄弟模块：`require` 会把这里焊死在装配那一刻的清单读取器上，
-- 包换掉它就跟着失效。
local function resolve(opts, deps)
  local pack, manifest = opts.pack, nil
  if type(pack) == "string" then
    local module = deps.manifest or package.loaded["pack.manifest"]
    if type(module) ~= "table" or type(module.manifest) ~= "function" then
      no("pack.content: 只给了目录，但 pack.manifest 没加载；传清单表或 deps.manifest")
    end
    manifest = module.manifest(pack)
    if not manifest then no(("pack.content: %s 不是包目录"):format(pack)) end
  elseif type(pack) == "table" then
    manifest = pack
  else
    no("pack.content: pack 必须是包目录或清单表")
  end

  local root = slash(trim(first(is_text, opts.dir,
    type(pack) == "string" and pack, manifest.dir, manifest.root, manifest.path) or ""))
  root = root:gsub("/+$", "")
  if root == "" then
    no(("pack.content: %s 没说它在哪个目录"):format(trim(manifest.name) or "包"))
  end
  return manifest, root
end

--- 读一个包携带的全部内容，读成调用方要装的那几份。
---
--- `opts.pack` 是包目录或清单表，`opts.dir` 是包所在目录（清单表自己不带）；
--- `opts.session` 里 `bare` 为真时不读任何文件；`opts.deps` 可传 `decode` / `env` /
--- `manifest`，都是宿主或兄弟模块还没接上时的替身。
--- 返回 `{persona, routes, context, look, injections, mcp}`，没带的字段是 nil。
function M.apply(opts)
  if type(opts) ~= "table" then no("pack.content: 需要一个表 { pack, session }") end
  local deps = type(opts.deps) == "table" and opts.deps or {}
  local manifest, root = resolve(opts, deps)
  -- 一次性子代理没有要画的页面，也没有值得继承的默认值（旧版 `--bare` 同样的理由）。
  if type(opts.session) == "table" and opts.session.bare then return { skipped = "bare" } end

  local out = {}
  for _, section in ipairs(SECTIONS) do
    if manifest[section[1]] then
      out[section[2]] = section[3](root, manifest[section[1]], deps)
    end
  end
  return out
end

return M
