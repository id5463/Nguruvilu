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

use anyhow::Result;
use mlua::{Lua, Table};
use rusqlite::types::Value as SqlValue;
use rusqlite::Connection;
use std::cell::RefCell;
use std::collections::HashMap;

// One open database, by integer handle. Handles rather than paths because a
// Lua caller should not be able to name a connection it did not open.
thread_local! {
    static OPEN: RefCell<HashMap<i64, Connection>> = RefCell::new(HashMap::new());
    static NEXT: RefCell<i64> = const { RefCell::new(1) };
}

pub fn install(lua: &Lua, host: &Table) -> Result<()> {
    let sq = lua.create_table()?;

    sq.set(
        "open",
        lua.create_function(|_, path: String| {
            let connection = Connection::open(&path)
                .map_err(|error| mlua::Error::RuntimeError(format!("opening {path}: {error}")))?;
            // WAL so a read never blocks the append that is writing the index,
            // and the append never blocks the search a model is waiting on.
            let _ = connection.pragma_update(None, "journal_mode", "WAL");
            let _ = connection.pragma_update(None, "synchronous", "NORMAL");
            let handle = NEXT.with(|n| {
                let mut n = n.borrow_mut();
                let id = *n;
                *n += 1;
                id
            });
            OPEN.with(|open| open.borrow_mut().insert(handle, connection));
            Ok(handle)
        })?,
    )?;

    sq.set(
        "exec",
        lua.create_function(|lua_ctx, (handle, sql, params): (i64, String, Option<Table>)| {
            let args = to_sql_values(params).map_err(as_lua)?;
            let _ = lua_ctx;
            OPEN.with(|open| {
                let open = open.borrow();
                let connection = open.get(&handle).ok_or_else(|| {
                    mlua::Error::RuntimeError(format!("no open database for handle {handle}"))
                })?;
                connection
                    .execute(&sql, rusqlite::params_from_iter(args))
                    .map(|n| n as i64)
                    .map_err(|error| mlua::Error::RuntimeError(format!("exec: {error}")))
            })
        })?,
    )?;

    sq.set(
        "query",
        lua.create_function(|lua_ctx, (handle, sql, params): (i64, String, Option<Table>)| {
            let args = to_sql_values(params).map_err(as_lua)?;
            OPEN.with(|open| {
                let open = open.borrow();
                let connection = open.get(&handle).ok_or_else(|| {
                    mlua::Error::RuntimeError(format!("no open database for handle {handle}"))
                })?;
                let mut statement = connection
                    .prepare(&sql)
                    .map_err(|error| mlua::Error::RuntimeError(format!("prepare: {error}")))?;
                let names: Vec<String> =
                    statement.column_names().into_iter().map(str::to_string).collect();
                let mut rows = statement
                    .query(rusqlite::params_from_iter(args))
                    .map_err(|error| mlua::Error::RuntimeError(format!("query: {error}")))?;
                let out = lua_ctx.create_table()?;
                let mut index = 0;
                while let Some(row) = rows
                    .next()
                    .map_err(|error| mlua::Error::RuntimeError(format!("row: {error}")))?
                {
                    index += 1;
                    let entry = lua_ctx.create_table()?;
                    for (position, name) in names.iter().enumerate() {
                        let value = row
                            .get::<_, SqlValue>(position)
                            .map_err(|error| mlua::Error::RuntimeError(format!("column: {error}")))?;
                        let cell = from_sql_value(lua_ctx, value).map_err(as_lua)?;
                        entry.set(name.as_str(), cell)?;
                    }
                    out.set(index, entry)?;
                }
                Ok(out)
            })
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
