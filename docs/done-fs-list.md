行数: 代码 41 / 注释 6
验证: 仓内 `cargo build` 仍卡在别人的模块（`host/net.rs` 与 `host/net/mod.rs`、`host/proc.rs` 与 `host/proc/mod.rs` 各两份，E0761 ×2），失败点不在本文件；本文件 `rustc --crate-type lib --emit=metadata -D warnings` → exit 0 无告警，`rustfmt --check` 无 diff。另在 `/tmp/listcheck` 挂 `#[path]` 跑了 7 项断言全过：a.txt(5B) / b.txt(0B) / sub(dir, size 0) 按名排序、无 `.`/`..`、mtime 落在当前秒、空目录返回空、缺目录报错带路径、传文件报错。
没做: 没加 `#[derive(Debug)]`（会改 Lua 可见契约？不会，但不属于本文件职责，调用方要 Debug 自己加）；没做递归、软链单独标记（按 `symlink_metadata` 语义当普通项列）、权限位/隐藏属性、非 UTF-8 文件名转码（直接报错）；没做 LRU 缓存或目录变更监听。
