行数: 代码 108 / 注释 16（另有 14 空行，共 138 行）

验证: 用 `./target/debug/ngu.exe`（真 Lua 5.5）跑 `I:\nguruvilu-v2\lua\session\list.lua` 原件，32 条断言全过（`32 passed, 0 failed`）。`host.json_decode` 还没实现（`host` 里目前只有 fs/sq/home/os/arch），测试给它挂了一份 Lua 写的替代解码器，被测的 `list.lua` 一行没改。覆盖：title/messages/updated_at、`injection`/`stats` 行不计入 messages、`<id>.lock` 存在即 running、分片数组正文、`created_at` 回退、末尾半行被丢、header 不在第一行、空文件/无 header/非法 UTF-8/目录名伪装 `.jsonl` 都跳过、40 字符按字符边界截断（中文不切半个字）、数字时间戳（秒/毫秒）归一成 header 的 ISO 形状且保留毫秒、`sessions` 目录不存在返回 `{}`、`sessions` 是文件返回 `nil, err`、没有 home 报错、updated_at 降序。另跑真实 home `C:/Users/a/.nguruvilu`：189 个会话 / 约 3.6 万条消息，1 秒出结果，消息总数与独立 Python 逐行统计一致。`_G` 前后对比：0 泄漏，导出只有 `list`。

`cargo build` **未通过**，需要主代理处理（都不在本文件内）：`host/net/mod.rs` 引的 `request.rs`/`stream.rs` 已出现但引用 `reqwest`，而 `Cargo.toml` 的依赖里没有 `reqwest`——要么加 `reqwest = { version = "0.12", features = ["json", "stream", "rustls-tls"] }`，要么让 net 那边先不引它。另：`session.list` 依赖的 `host.json_decode`（契约 3.5）至今没有任何 Rust 实现，本模块在它落地前跑不起来。

没做:
1. **不缓存，每次整目录重读。** 76 MB / 189 个会话实测 1~6 秒，因为数行只能把每个文件全读一遍（`host.fs.read_lines(path,1,0)`）。要快得靠 `host.sq` 建索引，那是 `session.search` 的事。
2. **`<id>.lock` 只判存在，不判陈旧。** 进程崩掉留下的 lock 会让会话永远显示 running；要判需要 pid + `host.proc.alive`，而 lock 文件的格式还没人定。
3. **`id` 信 header 而不是文件名。** 两者不一致时按 header 的 id 找 lock，没有回退到文件名。
4. **没有 `created_at` 字段。** 契约 5.3 的列表形状只有 `{id,title,messages,running,updated_at}`，任务里说的"读 header 拿 id/created_at"只把 `created_at` 用作 `updated_at` 的回退。
5. 没提交 git；测试脚本在 `C:\Users\a\AppData\Local\Temp\ngu-list-test\`，不进仓库。
