# 交付：`lua/message.lua`

- **文件**：`lua/message.lua`（282 行；纯函数与注释，零依赖）

- **导出**（`require "message"` 得到一张表）：
  - `message.user(text, images) -> message`
  - `message.assistant(text, tool_calls) -> message`
  - `message.tool_result(id, name, text) -> message`
  - `message.to_wire(messages) -> table`（新数组，不改原消息）
  - `message.text(msg) -> string`（nil 内容 -> `""`）
  - `message.id(msg) -> string`（稳定 id；没有就现算并写回 `msg.id`）
  - `message.system(text) -> message` —— 契约 5.4 没列，但内部形状里 `role="system"`
    合法，需要构造入口（否则手写表容易漏 id）。加它是额外的，不替换任何契约函数。

- **验证**：用仓库里已编好的 `./target/debug/ngu.exe`（Lua 5.5）跑了一份临时测试脚本
  （`lua/message.lua` 拷进临时目录，`NGU_LUA` 指向它，`init.lua` 里逐条断言），
  结果 `all message.lua assertions passed`，退出码 0。覆盖的点：
  - 构造出的消息**没有** `images`/`tool_calls` 字段（nil 不写进去）；`images = {}`
    和 `nil` 都收成"无字段"；裸字符串图片自动包成 `{url=...}`。
  - id 形状 `m-<hex>-<seq>`；同样内容的两条 `user("继续")` id 不同但哈希段相同；
    不同内容哈希段不同；`message.id(raw)` 对同一张表连调两次结果一致，且写回了
    `raw.id`。
  - `assistant(nil, calls)` 的 `content` 是 `nil`；`assistant("", calls)` 的空串也收成
    `nil`；`arguments` 缺省补 `"{}"`。
  - `to_wire`：system/user 走 `{role, content}`；带图 user 变成
    `{text, image_url}` 的 parts 且 `detail` 透传；assistant+tool_calls 输出
    `type="function"` 和嵌套 `["function"]={name, arguments}`，`content` 为 `nil`
    而不是 `""`；tool 输出 `{role, tool_call_id, content}` 且**不带** `name`；
    wire 条目上**没有**内部字段 `id`/`images`/`tool_calls`（除应有的）。
  - 原消息在 `to_wire` 之后未被改动；`to_wire(nil)` / `to_wire({})` 返回空数组。
  - 只有图的用户消息不附带空 text part。
  - 无全局变量泄漏（模块只有 `local M` 和若干 `local`）。

  期间发现并修掉一个真 bug：`{ function = {...} }` 在 Lua 里是语法错误（保留字），
  已改成 `["function"] = {...}`。如果只是"看一眼觉得对"，这一条会留到 `llm` 里才炸。

- **没做**：
  1. **哈希是 FNV-1a 32 位（8 hex 字符），不是 sha1**。任务允许这个退路，注释里写明了
     "这不是密码学哈希"。id 的唯一性由序号兜底，哈希只负责让前缀可读/可比。
     `make_id` 里保留了 `sub(1, 12)` 的形状，将来换 sha1 时这一行不用改。
  2. **没有 `message.system` 之外的角色构造**（无 `message.user_with_images` 之类的别名）；
     图片通过 `user` 的第二个参数走。旧 Rust 版的 `ImageAttachment.label/stored`、
     `image_mime`、`data_uri` 没搬：契约 5.4 的内部形状里没有这些字段，而且
     `data_uri` 要 base64，属于工具侧/`host` 侧的事，不该进这个消息模块。
  3. **id 不是跨进程稳定的**：`seq` 只保证同一进程内不重复。契约的原话就是"同一进程内
     不重复"，所以落盘后重新读回时，靠的是 `message.id()` 写回或会话里已存的 `id`，
     而不是重新算。这一条如果将来要求"跨进程一致 id"，得换方案（内容哈希去重），
     不在本任务范围内。
  4. 没跑全仓库的 `cargo build` 之外的集成验证（`init.lua` 里的 `ORDER` 还缺
     `state`/`settings`/... 等模块，整个内核现在还起不来）。验证方式是单独 `require`
     本模块。
