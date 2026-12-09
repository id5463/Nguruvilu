# UI 任务：事件归并成消息

**先读 `I:\nguruvilu-v2\docs\ui-总则.md`。**

## 边界

**只写：ui/src/services/events.ts**

## 代码上限

**200 行**（不含注释、空行）。

## 要实现

reduce(state, ev) 纯函数。规则：text 追加到最后一条 assistant 的 text；thinking 追加到 thinking；tool.start 往 tools 推一条；tool.end 按 id 补 body/ok/ms；usage 写 usage；turn.end 令 running=false；error 设 error。不改原对象。

## 交付

`docs/done-ui-events.md` 三行：行数 / 验证 / 没做。

40 步。
