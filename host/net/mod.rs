//! `host.net` — HTTP and server-sent events.

pub mod download;
pub mod proxy;
pub mod request;
pub mod sse;
pub mod stream;

pub use request::{request, Request, Response};
pub use sse::Event;
pub use stream::stream;

use anyhow::Result;
use mlua::{Lua, Table};

// 这里以前有一条 `type Outcome<T> = Result<T, String>`：`host.net` 的三个入口
// 都不返回它 —— `request`/`stream` 把 anyhow 的错转成一句 String 直接回给 Lua
// （`nil, err` 是 mlua 对 `Result::Err` 的约定，见 `net/mod.rs` 的 `message`），
// `download` 回的是表。`fs`/`proc` 各自留一份是因为那边真的按两值返回；
// 照抄到这里只会多一份没人用的别名。

fn message(error: anyhow::Error) -> String {
    format!("{error:#}")
}

/// 所有对外 HTTP 请求统一带的 User-Agent。
///
/// # 为什么必须显式设
///
/// 有的网关（commandcode 就是）在没有 User-Agent 的请求上直接回 **403**（Cloudflare
/// 前面那层挡的）。reqwest 不发 User-Agent 时不会自己补一个（curl 会，所以 curl 探针
/// 永远看不出这个问题）—— 内核那边就表现为「HTTP 403」，跟 key 错了长得一样。
/// 实测：同样的 key/body，带 UA 200，不带 UA 403。
///
/// 名字里带版本号：网关按来源标注区分调用方（用户的 plan 要求标注请求来源），
/// 统一一处写，四个 client（stream / 一次性 request / download / 内部回调）才算一致。
pub fn user_agent() -> String {
    format!("ngu/{}", env!("CARGO_PKG_VERSION"))
}

fn parse(lua: &Lua, raw: Table) -> mlua::Result<Request> {
    let headers = raw
        .get::<Option<Table>>("headers")?
        .map(|t| -> mlua::Result<Vec<(String, String)>> {
            let mut out = Vec::new();
            for pair in t.sequence_values::<Table>() {
                let pair = pair?;
                out.push((pair.get(1)?, pair.get(2)?));
            }
            Ok(out)
        })
        .transpose()?
        .unwrap_or_default();
    let _ = lua;
    Ok(Request {
        url: raw.get("url")?,
        method: raw.get::<Option<String>>("method")?.unwrap_or_else(|| "GET".to_string()),
        headers,
        body: raw.get("body")?,
        timeout: raw.get("timeout")?,
        idle_timeout: raw.get("idle_timeout")?,
        drain_after_stop_secs: raw.get("drain_after_stop_secs")?,
        proxy: raw.get("proxy")?,
    })
}

pub fn install(lua: &Lua, host: &Table) -> Result<()> {
    let table = lua.create_table()?;

    table.set(
        "request",
        lua.create_function(|lua, raw: Table| {
            let req = parse(lua, raw)?;
            Ok(request(req).map_err(message).map(|r| {
                let mut out = lua.create_table().ok();
                if let Some(ref mut out) = out {
                    let _ = out.set("status", r.status);
                    let _ = out.set("body", r.body);
                }
                out
            }))
        })?,
    )?;

    // Streaming: the callback has to outlive this call, so it is held in the
    // Lua registry rather than borrowed. The alternative — passing a borrowed
    // Function into a `Box<dyn Fn>` — cannot work, because the box makes no
    // promise about which Lua state it belongs to.
    // `drain_after_stop_secs`：第三位置参数，也认请求表里的同名字段（和
    // `idle_timeout` 一个规矩）。见 `stream.rs` 里 `run()` 那段 —— 回调说"停"
    // 之后还读多久，只有调用方（哪家协议、要不要等 usage 帧）知道答案。
    // 不给 = 0 = 说了停就关 socket（旧行为）。
    table.set(
        "stream",
        lua.create_function(|lua, (raw, idle, drain): (Table, Option<u64>, Option<u64>)| {
            let req = parse(lua, raw.clone())?;
            let callback: mlua::Function = raw.get("on_event")?;
            let key = lua.create_registry_value(callback.clone())?;
            let key_for_removal = lua.create_registry_value(callback)?;
            let state = lua.clone();
            let result = stream(
                req,
                idle,
                drain,
                Box::new(move |event| {
                    let Ok(callback) = state.registry_value::<mlua::Function>(&key) else {
                        return false;
                    };
                    let Ok(row) = state.create_table() else {
                        return false;
                    };
                    if row.set("event", event.event.clone()).is_err()
                        || row.set("data", event.data.clone()).is_err()
                    {
                        return false;
                    }
                    matches!(
                        callback.call::<mlua::Value>(row),
                        Ok(mlua::Value::Boolean(true)) | Ok(mlua::Value::Nil)
                    )
                }),
            );
            let _ = lua.remove_registry_value(key_for_removal);
            Ok(result.map_err(message))
        })?,
    )?;

    // 把 URL 落成文件，边下边算 sha256。字节流不经过 Lua 字符串 —— 经过一次 UTF-8
    // 解码，zip 就已经不是原来的字节了。
    table.set(
        "download",
        lua.create_function(|lua, spec: Table| {
            let url: String = spec.get("url")?;
            let path: String = spec.get("path")?;
            let timeout: Option<u64> = spec.get("timeout")?;
            // 不接 sha256 做校验：算出来的那个只回给调用方记账。
            let done = match download::download(&url, &path, timeout) {
                Ok(done) => done,
                Err(error) => return Ok(Err(message(error))),
            };
            let out = lua.create_table()?;
            out.set("status", done.status)?;
            out.set("path", path.as_str())?;
            out.set("bytes", done.bytes)?;
            out.set("sha256", done.sha256.as_str())?;
            Ok(Ok(out))
        })?,
    )?;

    host.set("net", table)?;
    Ok(())
}
