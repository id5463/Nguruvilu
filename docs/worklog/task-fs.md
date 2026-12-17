# 任务：写 `host/fs.rs`

## 你的边界

**只写一个文件：`I:\nguruvilu-v2\host\fs.rs`**

不许碰：`host/lib.rs`、`host/lua.rs`、`host/main.rs`、`host/net.rs`、`host/proc.rs`、`host/sq.rs`、`lua/` 下任何文件、`docs/契约.md`。

## 必读

`I:\nguruvilu-v2\docs\契约.md` 的**第三节 3.1**，那里有你要实现的全部函数签名。

## 要做到的

在 `host/fs.rs` 里实现这些函数，每个签名严格照契约：

```rust
pub fn read(path: &str) -> Result<String>
pub fn read_lines(path: &str, from: usize, count: usize) -> Result<Vec<String>>
pub fn write(path: &str, text: &str) -> Result<()>
pub fn append(path: &str, text: &str) -> Result<()>
pub fn exists(path: &str) -> bool
pub fn list(dir: &str) -> Result<Vec<Entry>>
pub fn remove(path: &str) -> Result<()>
pub fn mkdirp(path: &str) -> Result<()>
pub fn hash(path: &str) -> Result<String>
```

`Entry` 是一个 `pub struct`，字段 `name: String, is_dir: bool, size: u64, mtime: u64`。

另外加一个 `pub fn install(lua: &Lua, host: &Table) -> Result<()>`，把上面这些挂成 Lua 表 `host.fs`，字段名和契约里一致（`read`、`read_lines`、`write`、`append`、`exists`、`list`、`remove`、`mkdirp`、`hash`）。

## 硬性要求

1. **`write` 必须是原子的**：先写 `<path>.tmp.<uuid>`，flush，再 `rename`。理由写在注释里——半写的文件比没写更糟。
2. **`read_lines` 是 1-based**，`from=1` 是第一行。`count=0` 表示读到末尾。
3. **只读完整行**：`read_lines` 遇到末尾不完整的行（没有换行结尾）必须**丢掉**。理由：正在写的 JSONL 会读到半行，那是契约 10.3 的硬要求。
4. **`hash` 用 sha256**，用 `sha2` crate 的话会引入新依赖——**不要引入**。用 `std` 自己实现 sha256（约 80 行），或者改用 `std::collections::hash_map::DefaultHasher` 但**必须改名成 `hash_fast` 并在注释里说明它不是密码学哈希**。选后者更省事。
5. 每个公开函数上面写**为什么**存在，不是写**做什么**。
6. 不写防御性的静默返回。路径不存在就 `Err`，说清是哪个路径。

## 交付报告

写完在 `I:\nguruvilu-v2\docs\done-fs.md` 里写：

```
- 文件：host/fs.rs（多少行）
- 导出：哪些函数
- 验证：跑了什么命令、看到什么输出
- 没做：哪些契约里的点你没法做，为什么
```

## 你的步数预算

60 步。不够就在 `done-fs.md` 里说明做到哪里，不要假装做完。
