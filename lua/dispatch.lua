-- 路由表。名字 → 一条处理链，包注册在链头，内核注册在链尾。
--
-- # 为什么是"链"而不是"表里一个函数"
--
-- 包要能覆盖内核，但不能把内核实现弄丢。如果 register 是覆盖语义，包想"在
-- 内核写之前拦一下、不拦就放行"就没有地方可放行。链让每一层都能看一眼再决定
-- 是否调用下一层，覆盖和增强用同一种机制表达。
--
-- # 为什么 register 插链头
--
-- 内核先启动并注册默认实现，包后加载。只有"后注册的先跑"才能让包站在内核
-- 前面——这正是"包覆盖内核"的全部含义。反过来（追加到链尾）包永远轮不到。

local M = {}

-- 名字 → 数组，下标 1 是链头（最后注册的），末尾是内核默认。
--
-- 这个表是 private 的：模块只导出三个函数。外面拿不到链，就没法绕过 register
-- 直接改它，链的排序规则只有这一个文件说了算。
local handlers = {}

--- 把一个处理函数插到某个名字的链头。
---
--- 为什么先建链再 insert：第一次注册某个名字时链还不存在，如果这里不建，
--- 后面 call 就得区分"没这个名字"和"这是个空链"两种空，多一个状态没好处。
function M.register(name, handler)
  if type(name) ~= "string" or name == "" then
    error("dispatch.register: 名字必须是非空字符串", 2)
  end
  if type(handler) ~= "function" then
    error(("dispatch.register: %q 的处理函数必须是函数"):format(name), 2)
  end

  local chain = handlers[name]
  if not chain then
    chain = {}
    handlers[name] = chain
  end

  -- 插头部，不是追加：后注册的先跑，包才能站在内核前面。
  table.insert(chain, 1, handler)
end

-- 从链的第 index 层开始执行，并把"下一层"做成闭包交给这一层。
--
-- 为什么 next 是个闭包而不是导出的函数：层号是相对当前位置的，next(1) 在任何
-- 一层都表示"紧跟着我的那一条"。闭包把 name / chain / index 吃在自己的上值里，
-- 不放全局变量，所以同一个名字被协程并发调用时各自的 next 不会串位。
local function invoke(name, chain, index, args)
  local handler = chain[index]

  local function next_layer(layer, next_args)
    -- 没给层号时按 1 处理，等价于"放行到我后面那条"。
    local depth = layer == nil and 1 or layer

    if type(depth) ~= "number" or depth ~= math.floor(depth) or depth < 1 then
      -- 0 和负数会走回自己或更前面，那是死循环不是路由，所以同样拒绝。
      return nil, ("no layer %s for %s"):format(tostring(layer), name)
    end

    -- 没给 args 时把这一层收到的原样传下去：包最常见的写法是看一眼再放行，
    -- 漏写 args 时如果传 nil，内核会在一个不相关的地方收到空参数，很难查回
    -- 源头。
    if next_args == nil then
      next_args = args
    end

    local target = index + depth
    if target > #chain then
      -- 已经是链尾还往后要：给一个能读懂的错误，而不是对 nil 动手报
      -- "attempt to call a nil value"，那种回溯里看不出是缺层还是写错名字。
      return nil, ("no layer %d for %s"):format(depth, name)
    end

    return invoke(name, chain, target, next_args)
  end

  -- 错误直接往外抛，不 pcall：handler 内部炸了，调用方要看到真实的原因和
  -- 位置；在这里吞掉它只会把"哪个包写坏了"变成一句"调用失败"。
  return handler(args, next_layer)
end

--- 从链头开始调用，没有这个名字就明确说没有。
---
--- 为什么空链也报 no route：给一个没人接的名字返回裸 nil，调用方只能猜是
--- "没注册"还是"处理函数返回了 nil"，而后者是合法的。
function M.call(name, args)
  local chain = handlers[name]
  if not chain or #chain == 0 then
    return nil, ("no route %s"):format(tostring(name))
  end

  return invoke(name, chain, 1, args)
end

--- 列出所有注册过的名字，排序后返回。
---
--- 为什么排序：pairs 的顺序不保证，而这里的结果会进日志、进工具列表、进测试
--- 断言。顺序随便变会让"什么都没改"的两次运行输出不一样。
function M.names()
  local list = {}
  for name in pairs(handlers) do
    list[#list + 1] = name
  end
  table.sort(list)
  return list
end

--- 这个名字上有没有人接过。
---
--- 调用方要在"放行给内核默认实现"和"路由里有东西"之间做决定，而 `call` 在没人
--- 接时给的是一句错误字符串 —— 那既不能当结果用，也不该靠匹配错误文本去判断。
--- 没有这个函数，所有想接钩子的地方都得先调一次再读错误，那不是接口。
function M.has(name)
  local chain = handlers[name]
  return chain ~= nil and #chain > 0
end

return M
