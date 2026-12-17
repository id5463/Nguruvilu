行数: 代码 110 / 注释 36 / 空行 24（总计 170；上限 150 不计注释空行）。只写了 `lua/plugin/register.lua`，导出 `register(spec)` 和 `next(spec)` 两个函数。
验证: 跑了，用仓库里的真实 Lua 5.5（不是模拟）：`./target/debug/ngu.exe --script I:/opencode-tmp/plugreg/t{,2,3}.lua`，三轮 43+17+17=77 条断言全绿、各以 `ALL GREEN` 结束；`ngu --version` 仍是 `ngu 0.1.0 / Lua 5.5 / windows-x86_64`。
     覆盖：插件 register 后真的进链（`dispatch.call` 走插件）；`next(1)` 落到内核默认（trace `plug>kernel`）；插件不 next 时内核一次都没跑；
     两/三插件叠同一条路由各 `next(1)` 逐层下降（`b>a>base`、`d3>d2>d1>base`）；`next(2)` 跳层（`top>base`）；
     `plugin.next{layer=1}` 从链头进、只让开自己那一层，**不重跑站它上面的插件**；args 透传（含嵌套表与中文）、省略 args 与省略 layer 都按 1 处理；
     嵌套 next（handler 内部再 next）与原重入 `dispatch.call` 的预约栈互不吃掉、顺序 `p0>p1>base>base`；连发 5 次 next 内核恰好执行 5 次、预约不残留；
     同插件重复 register 返回 true 但**不再插一层**（重载后内核只跑 1 次）、重载换实现且位置不变；不同插件/不同路由互不干扰；
     无 handler 的进程插件注册成功、调用时返回 `nil, "…没有可执行的 handler…"` 而不是伪装成"路由没实现"；
     内层抛错时预约被 `pcall` 撤掉（抛错后下一次 next 仍走到正确层）、报错原文与位置保留（`error(err, 0)` 不追加本文件行号）；
     第二返回值（`nil, "内核说不行"`）原样透传；独层 next(1) 越界给 `no layer` 而非死循环；`layer=0/1.5`、args 非表、缺 plugin_id/name、handler 非函数全部拒绝且**失败后不留脏名字**；
     `spec.dispatch` 优先于 `package.loaded`；两个都没有时 register 返回 `false`+原因、next 返回 `nil`+原因；模块只导出两个键，`routes`/`waiting` 不外泄，无全局变量。
没做: 1) 没接 `lua/init.lua`——ORDER 里的 `"plugin"` 要的是 `lua/plugin.lua` 或 `lua/plugin/init.lua`，两者都还不存在，装配归主代理。2) **没做进程边界本身**：本文件只吃 `spec.handler` 这个 Lua 函数，
    把 `{"op":"register"}` / `{"op":"next"}` 帧翻译成一次调用的桥接在 `plugin/protocol.lua` 那一层；`host.proc` 是异步 spawn，而 `host.*` 契约要求同步返回，
    所以"帧进来→等下一条输出行"这一步必须由协议层配合，本文件不做、也没法单独做。3) 没做 unregister/按插件批量卸载（契约 §5.8 没列，卸载属于 pack/loader）。
    4) 没用 `host.log`：本仓库 `host.*` 目前只装了 fs/proc/net/sq，`host.log`、`host.now`、`host.uuid`、`host.json_encode` 在 `ngu.exe` 里都还是 nil（已实测），
    所以进不了链时改成返回 `false, 原因`，不去碰日志。5) 没跑 `cargo build`（本文件不涉及 Rust），没跑 `git commit`；测试驱动留在 `I:/opencode-tmp/plugreg/` 仓库外。
