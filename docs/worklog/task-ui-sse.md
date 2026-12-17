# UI 任务：SSE 客户端

**先读 `I:\nguruvilu-v2\docs\ui-总则.md`。**

## 边界

**只写：ui/src/services/sse.ts**

## 代码上限

**150 行**（不含注释、空行）。

## 要实现

connect(handlers) 用 EventSource('/api/events')。断开后指数退避重连（1s、2s、4s，最多 30s）。不要自己解析 SSE 帧——EventSource 已经做了。返回断开函数。

## 交付

`docs/done-ui-sse.md` 三行：行数 / 验证 / 没做。

40 步。
