行数: 代码 64 / 注释 17

验证: `NGU_LUA="C:/tmp/ngu-new-test/kernel" ./target/debug/ngu.exe` → `25 passed, 0 failed`。
  测试脚本在 `C:\tmp\ngu-new-test\kernel\init.lua`（仓外，不碰内核），用真的 `host.fs`，
  只替身了宿主还没装的 `host.json_encode`。覆盖：id 形状 `^\d{8}-\d{6}-[0-9a-f]{6}$`（22 字符）、
  id 里的日期/时分秒与 `created_at` 一致、`created_at` 是 `...T01:34:16.000Z` 形状、
  `messages = {}` 为空表、落盘文件恰好一行且以换行结尾、首行含
  `"type":"header"`/`id`/`created_at`/`updated_at`/`model`/`cwd` 且值正确、
  不传 cwd 时 header 里没有 `cwd` 键、两次调用 id 不同、
  `model` 缺失或为空串时 `error` 抛出且点名 model、参数不是表时也抛。

  跑不了 `cargo build` 和 `ngu --version`，两处都不是本文件：
  - `cargo build` 停在 `host/net/request.rs:54` `unexpected closing delimiter: }`（别人正在写的文件）。
  - `ngu --version` 停在 `lua/init.lua:79` `unfinished string near '"'`——工作区里那份
    `io.stderr:write(tostring(err) .. "\n")` 的 `"\n"` 是真实换行而不是转义，
    Lua 里这是语法错。两处都在我的边界外，没动。

没做: 宿主没实现契约 3.5 的 `host.now()`，现在退回 `os.time()*1000`，所以 `created_at`
  毫秒恒为 `.000Z`、同一秒内只靠 24 位随机后缀区分。宿主补上 `host.now` 后本文件不用改就自动恢复毫秒。
  另外没处理 `host.fs.mkdirp` 之前 `sessions` 目录不存在以外的竞争（`write` 前的 `exists` 是
  尽力而为的检查，不是排他创建）；内核里也没有 `<id>.lock` 的写入——契约里那是 `list` 判
  `running` 用的，不属于 `new`。
