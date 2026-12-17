行数: 代码 178 / 注释 19（不含空行；其中测试 117 行代码，实现 61 行）
验证: `cd I:\nguruvilu-v2\tmp\spawncheck && cargo clippy --all-targets` → 0 warning 0 error；`cargo test` → 6 passed / 0 failed（stdout 分行不带 \r、stderr 走独立回调、stdin 写入后关闭、400 行突发不堵死、cwd+env 生效、exe 不存在时报错里带 exe 名）。整仓 `cargo build` **不过**，但 0 条错误来自本文件，见下。
没做: 子进程的回收没做（`spawn` 拿到 pid 就返回，退出码留给 `query::wait`；两个 reaper 会抢同一个 status）；`install` 没做（`host/proc/mod.rs` 不归我改）；stdin 写完不等待/不报错（`let _ =`，调用方拿不到写入失败）；输出按字节读而非 `lines()`，非法 UTF-8 走 lossy 替换不报错。
