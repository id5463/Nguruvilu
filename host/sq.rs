//! `host.sq` — SQLite, for the session index and small state only.
//!
//! # What this is not
//!
//! It is not the session store. A session is a JSONL file, append-only, and that
//! stays true: the file is the truth and can be read, grepped, tailed and put in
//! git. This database holds a *derived* index over those files — which message
//! contains which word, in which session, at which line number. Losing it costs
//! one rebuild; losing the JSONL would cost the conversation.
//!
//! Keeping the two apart is also what lets `session.search` be fast without
//! making `session.read` depend on a database being healthy.
//!
//! # 索引坏了怎么办
//!
//! 因为它是派生物，坏掉的文件没有任何恢复价值：`open` 探到"不是 SQLite / 头坏了"
//! 就把 `index.sqlite`（连同 `-wal`/`-shm`）删掉重建，调用方的下一次查询自然拿到
//! 一份空索引，`session.search` 按 mtime 从 JSONL 补回来。绝不 panic —— 一个坏索引
//! 不该带走整个内核线程。
//!
//! # 这里刻意**不**做全库自检
//!
//! `PRAGMA quick_check` 在 43 MB 的真索引上实测 14 秒，而 `open` 是每次搜索都要走
//! 的路。所以探测只看 page 1（`PRAGMA schema_version`）：它已经能抓住"文件不是
//! SQLite"和"被截断/头坏了"这两类；页级损坏只有真读到那一页才发现 —— 那条路径在
//! `exec`/`query` 的错误分支里处理（同样删掉重建）。

use anyhow::Result;
use mlua::{Lua, Table};
use rusqlite::types::Value as SqlValue;
use rusqlite::{Connection, ErrorCode};
use std::cell::RefCell;
use std::collections::{HashMap, HashSet};
use std::rc::Rc;
use std::time::Duration;

/// 同时开着的连接上限。句柄只增不减，调用方忘了 `close`（或 pcall 之外抛了）时
/// 表会一直长；到上限就丢最老的（句柄严格递增，最小的那个就是最老的）。
const MAX_OPEN: usize = 64;

/// 等锁多久。多个工作进程会同时开/写同一个索引（搜索是按 mtime 惰性补索引的），
/// 要等锁而不是把 SQLITE_BUSY 直接抛给上层。
const BUSY_TIMEOUT_MS: u64 = 5_000;

struct Open {
    conn: Rc<Connection>,
    path: String,
}

// One open database, by integer handle. Handles rather than paths because a
// Lua caller should not be able to name a connection it did not open.
thread_local! {
    static OPEN: RefCell<HashMap<i64, Open>> = RefCell::new(HashMap::new());
    static NEXT: RefCell<i64> = const { RefCell::new(1) };
    /// 已经提示过的问题。WAL 设不上、索引被重建这类事是"一直如此"的，
    /// 每次调用都刷一行会把终端淹掉，提示一次就够。
    static SAID: RefCell<HashSet<String>> = RefCell::new(HashSet::new());
}

fn note(text: impl Into<String>) {
    let text = text.into();
    let first = SAID.with(|said| said.borrow_mut().insert(text.clone()));
    if first {
        eprintln!("[sq] {text}");
    }
}

pub fn install(lua: &Lua, host: &Table) -> Result<()> {
    let sq = lua.create_table()?;

    // home 在装模块之前就已经写进 host 表（见 `host/lua.rs`），这里取一份给 `open`
    // 当边界：Lua 传来的路径是不可信字符串，包能直接调到 `host.sq.open`，不设边界
    // 就是一个任意路径的读写口子（SQLite 会自己造文件，连目录都能污染）。
    let root: Option<String> = host.get::<Option<String>>("home").unwrap_or_default();

    sq.set(
        "open",
        lua.create_function(move |_, path: String| {
            check_path(root.as_deref(), &path).map_err(mlua::Error::RuntimeError)?;
            let connection = match connect(&path) {
                Ok(connection) => connection,
                // 坏掉的索引删了重建，而不是报错让人去收拾。
                Err(refused) if refused.corrupt => {
                    note(format!("索引 {path} 已损坏（{}），删掉重建", refused.message));
                    discard(&path);
                    connect(&path).map_err(|again| {
                        mlua::Error::RuntimeError(format!("opening {path}: {}", again.message))
                    })?
                }
                Err(refused) => {
                    return Err(mlua::Error::RuntimeError(format!(
                        "opening {path}: {}",
                        refused.message
                    )))
                }
            };
            let handle = NEXT.with(|n| {
                let mut n = n.borrow_mut();
                let id = *n;
                *n += 1;
                id
            });
            OPEN.with(|open| {
                let mut open = open.borrow_mut();
                if open.len() >= MAX_OPEN {
                    if let Some(oldest) = open.keys().min().copied() {
                        open.remove(&oldest);
                        note(format!(
                            "同时打开的库到 {MAX_OPEN} 个上限，关掉最老的句柄 {oldest}"
                        ));
                    }
                }
                open.insert(
                    handle,
                    Open {
                        conn: Rc::new(connection),
                        path: path.clone(),
                    },
                );
            });
            Ok(handle)
        })?,
    )?;

    sq.set(
        "exec",
        // `execute` 只跑第一条语句（尾巴被忽略）；调用方（`session.search`）每次一条，
        // 所以这里不改成批处理 —— 那会悄悄改变"一条语句一个答案"的约定。
        lua.create_function(|lua_ctx, (handle, sql, params): (i64, String, Option<Table>)| {
            let args = to_sql_values(params).map_err(as_lua)?;
            let _ = lua_ctx;
            with_conn(handle, "exec", |connection| {
                connection.execute(&sql, rusqlite::params_from_iter(args))
            })
            .map(|n| n as i64)
        })?,
    )?;

    sq.set(
        "query",
        lua.create_function(|lua_ctx, (handle, sql, params): (i64, String, Option<Table>)| {
            let args = to_sql_values(params).map_err(as_lua)?;
            // 先只把行取成值（借连接的那一段），再去建 Lua 表：连接不必被一路借到
            // Lua 那边，损坏时也才来得及先放手再删文件。
            let (names, rows) = with_conn(handle, "query", |connection| {
                let mut statement = connection.prepare(&sql)?;
                let names: Vec<String> =
                    statement.column_names().into_iter().map(str::to_string).collect();
                let mut cursor = statement.query(rusqlite::params_from_iter(args))?;
                let mut rows: Vec<Vec<SqlValue>> = Vec::new();
                while let Some(row) = cursor.next()? {
                    let mut cells = Vec::with_capacity(names.len());
                    for position in 0..names.len() {
                        cells.push(row.get::<_, SqlValue>(position)?);
                    }
                    rows.push(cells);
                }
                Ok((names, rows))
            })?;

            let out = lua_ctx.create_table()?;
            for (index, cells) in rows.into_iter().enumerate() {
                let entry = lua_ctx.create_table()?;
                for (name, value) in names.iter().zip(cells) {
                    let cell = from_sql_value(lua_ctx, value).map_err(as_lua)?;
                    entry.set(name.as_str(), cell)?;
                }
                out.set(index + 1, entry)?;
            }
            Ok(out)
        })?,
    )?;

    sq.set(
        "close",
        lua.create_function(|_, handle: i64| {
            OPEN.with(|open| open.borrow_mut().remove(&handle));
            Ok(true)
        })?,
    )?;

    host.set("sq", sq)?;
    Ok(())
}

/// 打开一条连接并把并发设置摆好。
fn connect(path: &str) -> std::result::Result<Connection, Refused> {
    let connection = Connection::open(path).map_err(|error| Refused {
        corrupt: is_corrupt(&error),
        message: error.to_string(),
    })?;
    // rusqlite 现在默认给 5 秒，但那是它的实现细节；显式设一次，别让它哪天变。
    if let Err(error) = connection.busy_timeout(Duration::from_millis(BUSY_TIMEOUT_MS)) {
        note(format!(
            "设 busy_timeout 失败：{error}（并发写同一索引时可能直接忙错）"
        ));
    }
    // 先把"这是不是一个 SQLite 文件"问清楚：文件坏了时后面两条 pragma 只会报
    // 同一件事，把真正的原因埋进噪声里。
    if let Err(error) = probe(&connection) {
        return Err(Refused {
            corrupt: is_corrupt(&error),
            message: error.to_string(),
        });
    }
    // WAL so a read never blocks the append that is writing the index,
    // and the append never blocks the search a model is waiting on.
    //
    // 失败要说话：静默退回 rollback journal 时读写会互相挡，症状是"偶发查询很慢/忙错"，
    // 不给一句提示就没人知道是这里 —— 但只提示一次，不每次调用都刷。
    if let Err(error) = connection.pragma_update(None, "journal_mode", "WAL") {
        note(format!(
            "设 journal_mode=WAL 失败：{error}（退回普通日志模式，并发读写会互相等）"
        ));
    }
    if let Err(error) = connection.pragma_update(None, "synchronous", "NORMAL") {
        note(format!(
            "设 synchronous=NORMAL 失败：{error}（保持默认 FULL，写更慢但不会丢）"
        ));
    }
    Ok(connection)
}

/// 只读 page 1 来确认文件是 SQLite 且头没坏。**不**在这里跑 `quick_check`（见文件头）。
fn probe(connection: &Connection) -> rusqlite::Result<i64> {
    connection.query_row("PRAGMA schema_version", [], |row| row.get::<_, i64>(0))
}

struct Refused {
    message: String,
    /// 换一个新文件就能好（文件不是 SQLite / 头坏了），而不是"打不开"（权限等）。
    corrupt: bool,
}

/// SQLite 报的错里，哪些意味着"这个索引没救了、删了重建最划算"。
fn is_corrupt(error: &rusqlite::Error) -> bool {
    matches!(
        error.sqlite_error_code(),
        Some(ErrorCode::NotADatabase) | Some(ErrorCode::DatabaseCorrupt)
    )
}

/// 删掉索引文件。`-wal`/`-shm` 一起删：只删主库的话，下次打开会把旧的 WAL 回放回来，
/// 等于没删。
fn discard(path: &str) {
    for suffix in ["", "-wal", "-shm", "-journal"] {
        let file = format!("{path}{suffix}");
        if let Err(error) = std::fs::remove_file(&file) {
            if error.kind() != std::io::ErrorKind::NotFound {
                note(format!("删不掉 {file}：{error}（下次可能还是读到坏索引）"));
            }
        }
    }
}

/// 索引只能开在 `<home>` 下面，且路径里不许有 `..`。
///
/// `..` 一律拒绝而不是规范化：拼出来的路径不该靠"算一下才知道它去哪"。
fn check_path(home: Option<&str>, path: &str) -> std::result::Result<(), String> {
    if path.is_empty() {
        return Err("host.sq.open: 路径是空串".to_string());
    }
    if path.contains("..") {
        return Err(format!("host.sq.open: 路径里不许有 `..`：{path}"));
    }
    // 没有 home（`--script` 之类还没定 home 的场合）就没有边界可立，只能放行。
    let Some(home) = home.filter(|home| !home.is_empty()) else {
        return Ok(());
    };
    let flat = |text: &str| -> String {
        let replaced = text.replace('\\', "/");
        // Windows 上同一个目录的两种大小写写法都可能出现（`I:/x` 与 `i:\X`）。
        if cfg!(windows) {
            replaced.to_lowercase()
        } else {
            replaced
        }
    };
    let at = flat(path);
    let root = flat(home);
    let root = root.trim_end_matches('/');
    // 只认"正好是 root 或以 root/ 开头"：字号前缀匹配会把 home 的兄弟目录放进来
    // （`h-host-sq2` 的前缀也匹配 `h-host-sq2evil/`）。
    let inside = at == root
        || at
            .strip_prefix(root)
            .map(|rest| rest.starts_with('/'))
            .unwrap_or(false);
    if !inside {
        return Err(format!(
            "host.sq.open: 索引必须开在 home（{home}）下面，收到 {path}"
        ));
    }
    Ok(())
}

/// 借一条连接跑一段 SQL，**不**把 `OPEN` 的表借（RefCell borrow）留到执行期间：
/// 连接是 `Rc` 克隆出来的一份，SQL 跑着的时候表可以随便被 re-entrant 的 `open`/
/// `close` 碰（以前持着 borrow 跑语句，一旦重入就是 RefCell panic），Lua 侧抛错也
/// 不会留下一个"一直借着"的表。
fn with_conn<T>(
    handle: i64,
    verb: &str,
    body: impl FnOnce(&Connection) -> rusqlite::Result<T>,
) -> mlua::Result<T> {
    let (conn, path) = OPEN.with(|open| {
        let open = open.borrow();
        let entry = open.get(&handle).ok_or_else(|| {
            mlua::Error::RuntimeError(format!("no open database for handle {handle}"))
        })?;
        Ok::<_, mlua::Error>((Rc::clone(&entry.conn), entry.path.clone()))
    })?;
    match body(&conn) {
        Ok(value) => Ok(value),
        Err(error) if is_corrupt(&error) => {
            // 页级损坏只有真读到那一页才发现。库文件删掉，下一次搜索的
            // `CREATE TABLE IF NOT EXISTS` 会把 schema 立回来 —— 这条错不该
            // 装作"查询失败"让人反复重试同一个坏文件。
            note(format!("索引 {path} 读取时报损坏（{error}），删掉重建"));
            OPEN.with(|open| open.borrow_mut().remove(&handle));
            // 先把两份引用都放掉：Windows 上文件开着就删不掉（共享冲突）。
            drop(conn);
            discard(&path);
            Err(mlua::Error::RuntimeError(format!(
                "{verb}: 索引已损坏并丢弃，重试即可重建：{error}"
            )))
        }
        Err(error) => Err(mlua::Error::RuntimeError(format!("{verb}: {error}"))),
    }
}

fn as_lua(error: anyhow::Error) -> mlua::Error {
    mlua::Error::RuntimeError(format!("{error:#}"))
}

/// Lua values arrive as a sequence; anything richer would need its own encoding
/// and the callers here pass strings and numbers only.
fn to_sql_values(params: Option<Table>) -> Result<Vec<SqlValue>> {
    let Some(params) = params else {
        return Ok(Vec::new());
    };
    let mut out = Vec::new();
    for value in params.sequence_values::<mlua::Value>() {
        let value = value?;
        out.push(match value {
            mlua::Value::Nil => SqlValue::Null,
            mlua::Value::Boolean(b) => SqlValue::Integer(i64::from(b)),
            mlua::Value::Integer(i) => SqlValue::Integer(i),
            mlua::Value::Number(n) => SqlValue::Real(n),
            mlua::Value::String(s) => SqlValue::Text(s.to_str()?.to_string()),
            other => {
                return Err(anyhow::anyhow!(
                    "host.sq params may be nil/bool/number/string, got {}",
                    other.type_name()
                ))
            }
        });
    }
    Ok(out)
}

fn from_sql_value(lua: &Lua, value: SqlValue) -> Result<mlua::Value> {
    Ok(match value {
        SqlValue::Null => mlua::Value::Nil,
        SqlValue::Integer(i) => mlua::Value::Integer(i),
        SqlValue::Real(f) => mlua::Value::Number(f),
        SqlValue::Text(t) => mlua::Value::String(lua.create_string(t)?),
        SqlValue::Blob(b) => mlua::Value::String(lua.create_string(b)?),
    })
}
