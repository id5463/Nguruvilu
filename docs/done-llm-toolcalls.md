行数: 代码 77 / 注释 17（`lua/llm/toolcalls.lua`，107 行含空行）

验证:
- `cargo build` **不通过**，但原因不属于本文件（本文件是纯 Lua，不参与编译）：
  `host/net.rs` 与 `host/net/mod.rs`、`host/proc.rs` 与 `host/proc/mod.rs` 同时存在，
  报 `E0761`。这是别的子代理正在写的宿主文件，我没有动它们。
- 用现成的 `./target/debug/ngu.exe`（Lua 5.5）实跑，两个临时脚本共 38 条断言全绿：
  - `NGU_LUA="I:/opencode-tmp/tc-kernel" ./target/debug/ngu.exe`
  - 结果 `24 passed, 0 failed` + `14 passed, 0 failed`，退出码 0。
  - 覆盖：串行分片拼接、4 路交错 × 5 片、乱序/稀疏 index 排序、函数名分片拼接、
    id 只认第一片、缺 `index` 时退回上一次的下标、2000 片大拼接、`finish` 可重复调用
    且不清空 `acc`、`acc` 里已有的别的字段不受影响、空参数补 `"{}"`、缺 name/id 给 nil、
    六种非法入参（nil acc / nil delta / 字符串 index / 负数 / 小数 / 非字符串参数）都抛错、
    无全局变量泄漏（require 前后比对 `_G`）、只导出 `push`/`finish`。
- 关掉宿主替身后另一条：`rawget(_G, ...)` 检查 + `_G` 键集合比对 -> `leaked: none`。

没做:
1. 没有解析 `arguments` 成表。契约的 `tool_call` 里 `arguments` 是字符串，解析是 `agent`/`tools`
   那侧的事；`host.json_decode` 目前还没实现（本次验证时确实调不到）。
2. 没有对"缺 `index` 且缺 `id`"的片做启发式归属，只看 `st.last`。真要区分只能靠 id，
   而这类网关实测都是单路调用。
3. 没做流中途的增量视图（每次 push 返回当前快照）——契约只要求 `push` + `finish`。
4. 没跑全仓库集成：`lua/init.lua` 的 `ORDER` 里 `llm` 还是单文件模块，`llm/toolcalls.lua`
   要等主代理在 `lua/llm.lua` 里挂上去才进内核。本条不属于我的边界。
