- 文件：lua/dispatch.lua（109 行）

- 导出：三个函数
  - `register(name, handler)` —— 插链头（`table.insert(chain, 1, handler)`），后注册的先跑
  - `call(name, args)` —— 从第 0 层（链头）开始，无此名字返回 `nil, "no route <name>"`
  - `names()` —— 所有注册过的名字，`table.sort` 后返回
  - `handlers` 是文件内的 local 表，未导出；已验证 `dispatch.handlers == nil`

- 验证：**跑过了**，用真实的 Lua 5.5（不是模拟）。
  - 机器上没有 `lua` 命令（`which lua lua5.4 luajit` 全空），所以没走独立解释器。
  - 改用 `host/lua.rs` 支持的环境变量 `NGU_LUA` 指一个最小内核目录，绕开 `lua/init.lua` 的
    "缺模块"报错（它要 require 18 个模块，目前只有 dispatch 存在）：
    - 测试脚本：`I:\nguruvilu-v2\tmp\test_dispatch.lua`
    - 最小宿主入口：`I:\nguruvilu-v2\tmp\kernel\init.lua`（dofile 上面的测试脚本）
  - 命令：
    ```
    cd I:\nguruvilu-v2
    NGU_LUA="I:/nguruvilu-v2/tmp/kernel" ./target/debug/ngu.exe
    ```
  - 结果：`49 passed, 0 failed` / `ALL GREEN`
  - 覆盖到的语义：
    - 契约 5.1 的场景原样跑通：内核注册 → 包注册 → 包放行 `next(1, args)` 落到内核默认；
      trace 为 `pack>kernel`，证明后注册的先跑
    - 包 `dry_run` 时直接返回，内核未被调用
    - 同名三次注册形成三层链，trace 为 `c>b>a`（整体反序），返回值来自链尾
    - `next(1)` 是相对层号不是绝对层号：每层 `next(1)` 依次走完 `top>mid>base`
    - `next(2)` 跳层：`top>base`，中间的没执行
    - `next()` 不写层号 = `next(1)`；`next(1)` 省略 args 时沿用本层 args（不会变成 nil）
    - 越界：`solo` 里 `next(1)` → `nil, "no layer 1 for solo"`；链尾再放行同样越界；
      `next(99)` → `"no layer 99 for far"`；`next(0)` 返回 nil 而非死循环
    - `call` 不存在的名字 → `nil, "no route nope.at.all"`，缺 args 时文案不变
    - `names()` 已排序、含全部已注册名字、同名多次注册只占一项
    - `register` 参数校验（非函数 / 空名字 / nil 名字被拒绝），且失败后不留脏名字
    - handler 抛错向外传播（不 pcall 吞掉），错误原文保留
    - handler 自己的第二个返回值原样带出

- 没做：
  - 没加锁（按硬性要求，Lua 单线程）
  - 没做 `unregister` / `replace` / 优先级 / 通配符路由 —— 契约 5.1 没要，YAGNI
  - 没有改 `lua/init.lua`，所以 `ngu.exe` 正常入口仍然会因为其余 17 个模块缺失而报错；
    这是预期状态，不是本次交付的缺陷
  - 没有提交 git，也没删 `tmp/`（临时验证产物留在原处，方便复核；`.gitignore` 未改）
