行数: 代码 172 / 注释 23（`lua/llm/api/openai-completions.lua`，共 211 行含 16 空行）

验证: `cargo build` 通过（`Finished dev profile`，只剩 `host/net/mod.rs` / `host/net/request.rs` 两个他人的 `Outcome` 未使用 warning）。真 Lua 5.5 跑了仓外脚本 `C:/Users/a/AppData/Local/Temp/ngu-oa/test.lua`（`./target/debug/ngu.exe --script ...`，替身只有宿主还没装的 `host.json_encode`/`json_decode` 和 `host.net.stream`），**73 passed, 0 failed**。覆盖：URL 拼接（`/v1` 补 `/chat/completions`、已是完整端点不重复拼、尾斜杠裁掉）、`Bearer` 头（空 key 不发，`NO_PROXY` 式本地端点不被 401）、`stream:true` + `stream_options.include_usage`、`system`/`tools` 经 wire 落到 `messages[1]` 与 `tool_choice:auto`、正文/推理分片累积、`usage` 单帧透传、工具调用分片按 index 拼回（两路并行、跨帧续片）且只在 finish 后各发一条 `tool_call`、`finish_reason` 与 `[DONE]` 同帧只发一个 stop、服务器不发 `[DONE]` 就断连接时补 stop、连 `finish_reason` 都没有时 `stop` 为 nil 但仍补一个结束事件、`on_event` 返回 `false` 与 `nil,"stop"` 都在当场静默（之后一个事件都不再发）、`on_event` 只返回裸 `nil` 不算停、流内 `{"error":...}`、坏 JSON 帧、传输层失败三种都返回 `nil, 原因`、`deps` 省略时从 `package.loaded` 找兄弟模块、缺兄弟模块时错误里点名是哪一个、缺 `model`/`on_event`/整个空前缀错误、非表参数抛错、宿主缺 `host.net.stream` 时点名报错、单帧同时带正文+推理+工具调用、模块表可调用、无全局变量泄漏。

没做:
1. **`host.net.stream` 与 `host.json_encode`/`host.json_decode` 宿主侧还没接线**（`host/net/mod.rs` 只装了 `net.request`，`host/lua.rs` 没装 json 两个）。本文件的调用签名按契约 3.2/3.5 写，宿主落地后不用改。所以**没有对真网关发过一次真实请求**。
2. **`host.net.mod.rs` 现在按 `{{name, value}}` 序列读 headers，契约 3.2 写的是 map**。我把两种形状同时放进 `headers` 返回值（数组项 + 同名键），哪一侧改了都不会静默丢鉴权头；这不是契约里的形状，属于临时兼容，接线后应删掉其中一种。
3. **没有做重试和超时预算**。重试属于 `host/net/stream.rs`（它已有 3 次连接重试），总超时用调用方传的 `timeout`/`idle_timeout`，本文件不自己计时。
4. **`tool_call` 的最终事件在 `finish` 时才发**，而不是每片发一次。分片拼到一半的形状对上层没有意义（`arguments` 还不是合法 JSON），所以只在流结束时一次给全。想让界面早期看到工具名，需要 `llm.toolcalls` 加一个增量视图，那不在本文件边界内。
5. **只认 `choices[1]`**（`n>1` 时其余 choice 丢弃），因为内核不用多候选；`logprobs`/`service_tier`/`system_fingerprint` 等响应字段一概不读。
6. **不处理 `reasoning_effort`、`parallel_tool_calls`、`response_format` 等 OpenAI 扩展参数**：`stream` 的入参只有任务给的那七个字段，多出来的一个都没有发明。
7. `lua/init.lua` 还没把 `llm.api.openai-completions` 加进 `ORDER`（`init.lua` 只有主代理能改），所以目前只能靠 `require` 直接加载，跑不了全内核集成。
