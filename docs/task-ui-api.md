# UI 任务：发消息与会话列表

**先读 `I:\nguruvilu-v2\docs\ui-总则.md`。**

## 边界

**只写：ui/src/services/api.ts**

## 代码上限

**120 行**（不含注释、空行）。

## 要实现

prompt(text, session)、sessions()、openSession(id)、cancel(session)。全部 fetch + JSON。失败时抛带 message 的 Error，不要静默返回空数组。

## 交付

`docs/done-ui-api.md` 三行：行数 / 验证 / 没做。

40 步。
