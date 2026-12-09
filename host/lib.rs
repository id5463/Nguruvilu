//! The Rust host: the four things Lua cannot do well.
//!
//! Every module here is a service Lua calls through `host.*`. Nothing in this
//! crate knows what an agent is, what a tool is, or what a session is — those
//! are Lua's. If a function here mentions any of them, it belongs in `lua/`.

pub mod cancel;
pub mod fs;
pub mod http;
pub mod lua;
pub mod net;
pub mod proc;
pub mod session_read;
pub mod sq;
pub mod window;
