行数: 代码 105 / 注释 10
验证: `cargo build` 通过（仓库已有 reqwest 0.12，无需再加）；`./target/debug/ngu.exe --version` 正常；用 `--script` 跑 `host.net.request`：本地 Python 服务器 GET 200、POST 201、500 原样返回，`timeout=1` 对 4 秒慢响应 1.02s 断开且不重试，连接被拒 3 次共约 6.7s（200ms+400ms 退避），`HTTP_PROXY=http://127.0.0.1:9` 生效、`NO_PROXY=127.0.0.1` 后直连，非法 proxy 串和非法 method 在发请求前报错，`https://example.com` 200。同一份文件也在临时 crate 里单独编译过，零警告。
没做: `host/net/mod.rs` 里 `request` 只把 status 和 body 回填给 Lua，headers 没映射（那个文件不归本文件管）；`ALL_PROXY`/`NO_PROXY` 只认全大写和全小写两种拼写；SOCKS 代理靠 reqwest 的 scheme 判断，没单独测。
