行数: 代码 197 / 注释 28（不含空行；`awk` 按"非空且非 `--` 开头"计代码）

验证: 跑了 `./target/debug/ngu.exe --script I:/opencode-tmp/amtest/test.lua` → `anthropic-messages: 45 passed, 0 failed`，
退出码 0；`test2.lua` → `extra: 10 passed, 0 failed`。仓库外的临时内核目录 `I:/opencode-tmp/amtest/`
（复制了 `lua/llm/`，给 `host.json_encode/decode` 写了一个最小替身——宿主里这两个还没实现），
仓库里只多出 `lua/llm/api/anthropic-messages.lua` 一个文件。覆盖：请求体（顶层 `system` 字符串/列表/
历史里的 system 消息三种、`max_tokens` 默认 8192 与透传、`stream:true`、`tools` 的 `schema`/`parameters`
→`input_schema`、无参工具补空 object schema、`tool_choice:{type="auto"}`、无 tools 时不发字段）、
消息转换（`role="tool"` → user 里的 `tool_result` 块、并行多条工具结果并进同一条 user、相邻同角色合并、
空内容消息跳过、assistant 文本块 + `tool_use` 块且 `arguments` 字符串解成 `input` 对象、图片
`data:` URL 走 base64 源 / http 走 url 源、已是块形状的内容透传、不改原消息）、鉴权（`x-api-key` +
`anthropic-version: 2023-06-01`，空 key 不发 `x-api-key`，headers 同时给 map 和 `{{name,value}}` 两种形状）、
端点（`/v1` 补 `/messages`、完整路径不再拼）、流（`message_start` 的输入 usage 与 `message_delta` 的输出
usage 合并成一份、thinking/text 增量、`input_json_delta` 分片拼回、`stop_reason`、`message_stop` 只发一次
`stop`、不发 `message_stop` 就断连时补收尾、`ping` 帧跳过、帧里 `error` 返回原因、坏 JSON 报错、
`on_event` 返回 `nil,"stop"` 能中止、传输层失败带原因、只有 `data` 没有 `event:` 行时按 payload 的 `type` 走）、
缺 `model`/`on_event` 与坏 `arguments` 抛错、无全局变量泄漏、模块表只导出 `stream`。

没做:
1. 端到端**没跑**：`host.net.stream` 还没挂进 `host/lua.rs`（`host/net/mod.rs` 的 `install` 只装了 `request`），
   `host.json_encode` / `host.json_decode` 在宿主里也还不存在。本文件通过 `opts.deps.net` 注入假 `net` 验证，
   等宿主补齐后才算真正接通。
2. 没有发 `temperature` / `top_p` / `top_k` / `thinking`（扩展推理预算）/ `metadata` / `stop_sequences`：
   任务只给了 `{model, messages, tools, system, key, base_url, on_event}`，这些属于 `settings` 与采样参数，
   等主代理确认字段名再加，不自己发明契约外的入参（`max_tokens` 是例外：Anthropic 必填，不给就 400）。
3. `tool_choice` 只发 `{type="auto"}`，没有暴露 `any` / `tool` 强制调用——入参里没有这个开关。
4. 没有做 prompt cache 的 `cache_control` 打点：那需要知道"哪一段是稳定前缀"，属于 `context` 层。
5. `signature_delta`（thinking 签名）和 `citations_delta` 被丢掉：内部事件形状里没有它们的去处，
   多轮带 thinking 的历史回传时 Anthropic 会要求原样带回签名——这一点没做，需要 `message` 层先有字段。
6. 没做 429/5xx 的重试与退避：`host.net.stream` 只对连接失败重试，其余交给调用方。
