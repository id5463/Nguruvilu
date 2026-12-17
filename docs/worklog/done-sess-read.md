行数: 代码 166 / 注释 22（总 208 行，空行 20）

验证: `NGU_LUA=C:/tmp/ngu-readtest NGU_HOME=C:/tmp/ngu-readtest/home ./target/debug/ngu.exe`
（临时入口 + 临时会话，均在 `C:\tmp\ngu-readtest`，不进仓库）→ `38 passed, 0 failed`。
另跑真实会话 `20261109-184157-8ba825`（13,823 条，18 MB）：
`./target/debug/ngu.exe --script C:/tmp/ngu-readtest/real.lua` 得到
`window from=100 count=3 → n=3`、`around=5000 → from=4999 n=3`、`grep "exit code" → total=13823 hits=5`。
`cargo build` **未通过**，但不是本文件的问题：`host\net\mod.rs` 缺 `stream`、`host\net\request.rs`
缺 `reqwest` 依赖（主代理需在 `Cargo.toml` 加 `reqwest`，并补 `host/net/stream.rs`）。

没做: ①`host.json_decode` 还没被任何 host 模块挂上（`host/lua.rs` 只 install 了 `fs`/`sq`），
验证时在临时 harness 里补了个纯 Lua 解码器当桩，真机上需要主代理挂 `host.json`；②grep 是全扫，
13,823 条在 serde_json 下约 0.1 s/万行量级，但 7,299 条以上的会话仍会明显慢，走 `host.sq` 索引
的 `session.search` 才是快路径（那是 `search.lua` 的活）；③`grep` 的 `from` 固定返回 0（命中不连续，
没有连续起点可报），调用方看每条自己的 `idx`；④多关键字 grep（`grep={"a","b"}` 取交集）没做；
⑤`around` 只认单条 id/序号，没做 `radius=0` 之外的"读到第 N 条为止"语义。
