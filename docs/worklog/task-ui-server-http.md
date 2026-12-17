# UI 任务：HTTP 服务端（Rust）

**先读 `I:\nguruvilu-v2\docs\ui-总则.md`。**

## 边界

**只写：host/http.rs**

## 代码上限

**200 行**（不含注释、空行）。

## 要实现

serve(addr, kernel)。路由：GET / 给 ui/dist/index.html；GET /assets/* 静态文件；GET /api/events 是 SSE 流；POST /api/prompt（body {text, session}）；GET /api/sessions；POST /api/cancel（body {session}）。用依赖最少的 crate（tiny_http 或 hyper）。只写这一个文件，host/lib.rs 由主代理改。报告里说明要加什么依赖。

## 交付

`docs/done-ui-server-http.md` 三行：行数 / 验证 / 没做。

40 步。
