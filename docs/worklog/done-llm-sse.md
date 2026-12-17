行数: 代码 179 / 注释 15（不含空行；`awk` 按"非空且非 `--` 开头"计代码）

验证: 跑了 `NGU_LUA=I:/opencode-tmp/ssetest/lua ./target/debug/ngu.exe`（仓库外的临时
内核目录，只为本文件建了一个 `init.lua` + 一个最小 `host.json_decode` 替身，仓库里只
多出 `lua/llm/sse.lua` 一个文件），输出 `sse.lua: 62 checks passed`，退出码 0。
覆盖：`content`→text、`reasoning_content`/`reasoning`/`reasoning_details`→thinking、
工具调用首片（index/id/name/arguments）与续片（只带 arguments）、一帧内多个并行调用、
`usage` 的 `prompt_tokens|input_tokens`、`completion_tokens|output_tokens`、
`prompt_tokens_details.cached_tokens` 等五种 cached 别名、`cache_creation_*`、
`reasoning_tokens`、字符串/整值浮点计数被读成数字而 `-1`/`4.5` 退回 nil、`finish_reason`
→stop 且同帧 usage 排在 stop 之前、`[DONE]`→stop、空帧返回空表、坏 JSON / `{"error":...}`
/ `{"error":"..."}` 返回 `nil, 原因`、无 choices 与空 choices 返回空表、单帧
thinking+text+tool_call 的顺序、模块表可调用（`sse{...}` 等价 `sse.sse`）、无全局变量泄漏。

`cargo build` **没通过**，失败点全在别人的文件上，与本次改动无关：
`host/net/request.rs` 与 `host/net/stream.rs` 用了 `reqwest`（`Cargo.toml` 里还没有这个
依赖，27 个错误全是 `unresolved import reqwest` / `cannot find crate reqwest` 以及由它
带出的 5 个 `E0277`）。**需要主代理做**：在 `Cargo.toml` 加
`reqwest = { version = "0.12", features = ["json", "stream", "rustls-tls"] }`
（或等 `net-request` 子代理确认它实际要的特性）。本次没有依赖 `reqwest`，Lua 侧不受影响。
另外 `host.json_decode` 在宿主里还没实现（`host/lua.rs` 只装了 `fs`/`sq`），本模块通过
测试替身验证，等它落地后才算真正接通。

没做:
1. **只覆盖 OpenAI Chat Completions 的 `data: {...}` 形状**，任务边界如此。Anthropic 的
   `content_block_delta` / `message_delta` 不在本文件的职责里，将来由
   `lua/llm/api/anthropic-messages.lua` 自己翻。
2. **没有做跨帧累积**：`sse`/`all` 是纯函数，一次只看一帧。工具调用的分片拼接归
   `lua/llm/toolcalls.lua`（`push`/`finish`），本文件只把 `delta` 按 wire 的嵌套形状
   （`["function"] = {name, arguments}`）原样交出去，两个模块的键名是对齐的。
3. **`stop` 有两个来源**：`finish_reason` 有值时给 `{kind="stop", reason=...}`，`[DONE]`
   给 `{kind="stop"}`（无 reason）。一帧里既有 `finish_reason` 又拿到 `[DONE]` 时，
   消费者会看到两个 stop —— 这是有意的（`reason` 是厂商语义，`[DONE]` 是传输层结束），
   收尾逻辑要幂等。
4. **`choice.index` 被忽略**：只读 `choices[1]`。Chat Completions 的流式响应只有一条
   choice，多 choice 是 `n>1` 的少数路径，内核不用。
5. `sse` 的第二返回值是"同一帧剩下的事件"，契约里没有这个形状（契约只写
   `on_event` 收单个事件）。这是给同一帧里推理+正文+工具调用同时到达时用的；调用方
   只用第一个返回值也不会错，但会丢同帧的后续片段 —— 接 `llm.stream` 时应改用
   `sse.all` 遍历。
