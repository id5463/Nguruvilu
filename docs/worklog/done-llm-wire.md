行数: 代码 179 / 注释 16（不含空行；`awk` 按"非空且非 `--` 开头"计代码）

验证: 跑了 `NGU_LUA=I:/opencode-tmp/wiretest/lua ./target/debug/ngu.exe`，输出
`wire.lua: 44 checks passed` 与 `extra: all passed`，退出码 0。
测试脚本放在仓库外的 `/tmp/wiretest`（`I:\opencode-tmp\wiretest`），借宿主现有的
`NGU_LUA` 环境变量把内核目录指过去，仓库里只多出 `lua/llm/wire.lua` 一个文件。
覆盖：默认 `stream=false`/显式 true、assistant 带 tool_calls 时 `content` 不写空串、
tool 消息不带 `name`、`nil` content 保持 `nil` 而显式 `""` 保留、裸字符串图片、
`detail` 透传、无 url 图片丢弃、只有图的 user 不加空 text part、system 字符串/
单条消息/消息列表三种入参、空 system 省略、tools 的 `schema`→`parameters` 与
缺省空 schema、`tool_choice="auto"`、空 tools 不发字段、已经是 wire 形状的
tool_calls 原样透传、`arguments` 缺省补 `"{}"`、缺 model / 缺 role / 工具有项缺 name
三种报错、输入表未被就地改写、模块表可调用（`wire{...}` 与 `wire.build` 等价）、
无全局变量泄漏。

没做:
1. `cargo build` **没通过**，但失败点在别人的文件上，与本次改动无关：
   `host/lib.rs` 的 `pub mod net;`/`pub mod proc;` 同时存在 `host/net.rs` 与
   `host/net/mod.rs`、`host/proc.rs` 与 `host/proc/mod.rs`，报 E0761 二义性。
   另外 `lua/init.lua` 第 79、85 行的字符串字面量里含有真实换行（`io.stderr:write(... .. "\n")`
   被写成了断行的字面量），导致 `ngu --version` 报 `unfinished string`。这两处都不在
   我的边界内，一个字没动。
2. **没有发 `temperature` / `max_completion_tokens` / `reasoning_effort` / `top_p`**：
   任务只给了 `{model, messages, tools, system, stream}` 五个字段，这些属于
   `settings` 和 `llm/api/openai-completions.lua` 的采样参数，等主代理确认入参形状
   后再加，免得我现在发明一个契约外的字段名。
3. **没做端点兼容的降级**：旧版有"某个端点拒了 `reasoning_effort` 这个拼写就记住、
   以后不再发"的机制（`note_refused_effort`）。那需要跨请求的状态，属于 `llm` 层的
   `retry`/`api` 模块，不在"内部消息 → 请求体"这一件事里。
4. **没有做消息历史里的图片降级**：旧版按 `tool_image_allowed(base_url, model)` 决定
   工具结果里的图片发不发。这里一律转换，因为本文件不知道端点。
5. **`strict` 透传但不校验**：工具定义上的 `strict` 原样带过去，不检查 schema 是否
   满足 OpenAI 的 strict 要求（那要求 `additionalProperties: false` 和全字段
   `required`），校验属于 `tools/schema.lua`。
