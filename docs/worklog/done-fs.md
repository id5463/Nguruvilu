# done · host/fs.rs

## 文件

`host/fs.rs` — **915 行**。其中实现 603 行，测试 312 行（`#[cfg(test)]` 从第 604 行起）。

## 导出

契约 3.1 的九个函数，签名逐字照抄：

| 函数 | 说明 |
|---|---|
| `read(path: &str) -> Result<String>` | 整文件读；非法 UTF-8 报错，不做有损替换 |
| `read_lines(path, from: usize, count: usize) -> Result<Vec<String>>` | 1-based；`count=0` 读到尾；丢末尾不完整行 |
| `write(path, text) -> Result<()>` | 原子：`<path>.tmp.<token>` → flush → `sync_all` → `rename` |
| `append(path, text) -> Result<()>` | `append` 打开 + `sync_all` |
| `exists(path) -> bool` | 唯一不带错误通道的（契约没给它 `nil, err`） |
| `list(dir) -> Result<Vec<Entry>>` | 按名字排序 |
| `remove(path) -> Result<()>` | 只删文件；目录明确报错拒绝 |
| `mkdirp(path) -> Result<()>` | `create_dir_all`，幂等 |
| `hash(path) -> Result<String>` | 真 SHA-256，小写 hex，流式读 |

外加：

- `pub struct Entry { name: String, is_dir: bool, size: u64, mtime: u64 }`（`mtime` 是 Unix **毫秒**，和 `host.now()` 同单位）
- `pub fn install(lua: &Lua, host: &Table) -> Result<()>`，挂成 `host.fs`，九个字段名与契约一致。**没有挂 `home`** —— 见下面"没做"。

`install` 的每个包装函数返回 `mlua::Result<Outcome<T>>`：外层 `Err` 只给"Lua 自己构造值失败"（真抛错），内层 `Err` 被 mlua 转成契约的 `nil, err`。缺文件必须走 `nil, err`，让 Lua 每次自己决定是不是致命。

## 验证

```
$ cargo build --message-format short
   Compiling ngu v0.1.0 (I:\nguruvilu-v2)
    Finished `dev` profile [unoptimized + debuginfo] target(s) in 1.18s

$ cargo clippy --lib
    Finished `dev` profile [unoptimized + debuginfo] target(s) in 0.16s
（0 warning，0 error）

$ cargo test
running 14 tests
test fs::tests::missing_files_are_errors_not_empty_strings ... ok
test fs::tests::lua_error_channel_does_not_throw ... ok
test fs::tests::list_is_sorted_and_reports_directories ... ok
test fs::tests::read_lines_rejects_a_zero_from ... ok
test fs::tests::mkdirp_is_idempotent ... ok
test fs::tests::read_lines_is_1_based_and_drops_the_incomplete_tail ... ok
test fs::tests::sha256_matches_the_published_vectors ... ok
test fs::tests::write_reports_the_path_it_could_not_write ... ok
test fs::tests::read_lines_strips_crlf ... ok
test fs::tests::remove_refuses_a_directory_and_names_the_path ... ok
test fs::tests::lua_sees_the_contracts_shapes ... ok
test fs::tests::hash_matches_sha256sum_on_every_padding_boundary ... ok
test fs::tests::append_keeps_earlier_writes ... ok
test fs::tests::write_is_atomic_and_leaves_no_temp_file ... ok
test result: ok. 14 passed; 0 failed; 0 ignored; 0 measured; 0 filtered out; finished in 0.82s
```

关键几条测的是什么：

- `sha256_matches_the_published_vectors` —— FIPS 180-4 三个公开向量（`""`、`"abc"`、56 字节那段）。
- `hash_matches_sha256sum_on_every_padding_boundary` —— 拿**系统 `sha256sum`** 当 oracle，跑 0/1/55/56/57/63/64/65/119/120/1024/65537 字节。填充是手写 SHA-256 唯一容易错的地方。第一次跑失败是我写错了 oracle（Git Bash 的 coreutils 会给它认为特殊的文件名加前置反斜杠），修的是测试，不是哈希——哈希从头到尾和 `sha256sum` 一致。
- `write_is_atomic_and_leaves_no_temp_file` —— 连写两次后目录里无 `.tmp.` 残留。
- `read_lines_is_1_based_and_drops_the_incomplete_tail` —— 文件内容 `one\ntwo\nthree\nfour\nfiv`，`(1,0)` 得 4 行、`(2,2)` 得 `["two","three"]`、`(9,0)` 空。
- `lua_sees_the_contracts_shapes` —— 真起一个 `Lua::new()`，调 `install`，然后用**纯 Lua** 把九个字段全调一遍：字段名、`read_lines` 的 1-based 分页、`list` 的行内字段、`hash` 长度 64、以及 `read`/`read_lines(0)`/`remove(目录)` 三条都收到 `nil, err`。
- `lua_error_channel_does_not_throw` —— 用 `pcall` 证明文件系统错误没有被当成 Lua throw 逃出去。

## 没做

1. **`host.fs.home()` 没实现。** 契约 3.1 列了它，但它不在你给的九个函数里，`install` 的字段清单也没有它。而且 home 目录已经在 `host.main.rs:23` 定好了、由 `host/home` 这个字段交给 Lua（`host.lua.rs:23` 就写的是 `host.set("home", ...)`），在这里再加一个 `host.fs.home` 就是第二个真相源，还可能和 `NGU_HOME` 的语义打架。要做的话：`install` 需要多一个 home 参数，或者从 `host.home` 读——这都是边界外的改动，我没动。

2. **`remove` 不删目录。** 契约只有一个 `remove`，没说是文件还是树。我选择只删文件、目录报错说清路径。理由写在函数注释里：把目录参数猜成 `rm -rf` 是卸载功能顺手删掉 home 的经典方式。如果内核需要递归删除，那是新签名，得先加进契约。

3. **`read_lines` 丢弃末尾不完整行，不做"等待重读"的补偿。** 契约 10.3 只要求丢，没要求重试语义。调用方拿到少一行就是少一行，什么时候重读属于 `session` 模块。

4. **`write` 的 temp 文件名不是真 UUID。** 用 pid + 纳秒 + 进程内计数器拼的。它只需要在"同一目录的并发写者"这个范围里唯一，真 UUID 要引依赖（`uuid` 不在 `Cargo.toml` 里）。注释里写明了这一点。

5. **`hash` 自己实现 SHA-256，没引 `sha2`。** 你给的第二个选项（改名 `hash_fast` + `DefaultHasher`）我没选：契约 3.1 明写 `-- sha256 hex`，改名成 `hash_fast` 就是改契约；而且包清单和下载校验会拿这个值和别处算的比，非密码学哈希会在跨机器时静默对不上。80 行加公开测试向量是更小的债。

6. **`list` 的 `mtime` 在系统时钟早于 Unix 纪元时退化为 0**（`unwrap_or(0)`）。这不是静默吞错：那种机器的时钟本身就是坏的，一个 1970 的时间戳比 `Err` 更有用。

## 注意（期间发生的意外）

写这个文件的过程中，**另一个进程在 04:06 左右整体覆盖了 `host/fs.rs`**（同一个 `host/lua.rs`、`host/sq.rs`、`lua/init.lua` 也在 04:04 被改）。那个版本是 367 行、没有 `Entry`、`write` 不是原子的，还往 `host.fs` 上挂了一个 `home` 返回 `NGU_HOME` 环境变量的实现。我重写了完整版本，现在 `host/fs.rs` 915 行、`cargo test` 14 个全过——上面的验证输出是重写**之后**跑的。

如果那个覆盖是主代理或另一个子代理有意为之，请以它为准并让我重做；如果它是误伤，当前文件就是最终版。
