行数: 代码 94 / 注释 28（空行 17，总计 139；代码上限 150）

验证: 用真实的 Lua 5.5 跑过（机器上没有 `lua` 命令，所以走 `NGU_LUA` 最小内核绕过 `lua/init.lua` 的 18 模块检查）——
    cd I:\nguruvilu-v2 && NGU_LUA="I:/nguruvilu-v2/tmp/kernel-state" ./target/debug/ngu.exe
    -> `Lua Lua 5.5` / `41 passed, 0 failed` / `ALL GREEN`，EXIT=0
    测试脚本 `I:/nguruvilu-v2/tmp/test_state.lua`，入口 `I:/nguruvilu-v2/tmp/kernel-state/init.lua`。
    覆盖：嵌套读写、false 与"没有"区分、数组与混合键排序（数字在前、不报错）、数组数字段
    `read("arr.2")`、深层自动建表、越过标量 read 返回 nil 而 write 抛错、空路径/空段/nil 值/nil 路径
    全部抛错并说明哪一步坏、keys 排序且缺失返回 `{}`、publish/fetch 引用保真（改对象能通过 fetch 看见）、
    函数和带环表可 publish、同名树值与活对象互不干扰、publish 覆盖、参数校验、无全局泄漏。
    `cargo build` **未通过，但与本文件无关**：`host/` 里 `net.rs`/`net/mod.rs`、`proc.rs`/`proc/mod.rs` 同时存在，
    E0761 模块歧义（并行 agent 的产物），需主代理删掉其中一份。本次只新增 `lua/state.lua`，未碰任何 Rust 文件。

没做: 没做落盘/快照钩子（契约 §5.1 只列了五个函数；`host.proc.exit` 里"调 state 的落盘钩子"需要主代理在
    契约里定义钩子签名后再加）；没做树节点的删除语义（`write(path, nil)` 按契约必须给值，删除先不做）；
    没做 publish 的撤销/枚举；没加锁（Lua 单线程）。
    验证用的 `tmp/test_state.lua`、`tmp/kernel-state/init.lua` 跑完即删（为守住"只写 lua/state.lua"的边界），
    复现方法见上面 `验证:` 那两行。
