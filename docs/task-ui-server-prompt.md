# UI 任务：HTTP 请求→内核调用

**先读 `I:\nguruvilu-v2\docs\ui-总则.md`。**

## 边界

**只写：lua/server/prompt.lua**

## 代码上限

**150 行**（不含注释、空行）。

## 要实现

prompt.handle({text, session, emit})。做法和 cli.run 一样：装配 agent、跑、把事件转发。已经写好的 cli.run 可以整个复用，只是把 on_event 换成发给 HTTP 的那个。

## 交付

`docs/done-ui-server-prompt.md` 三行：行数 / 验证 / 没做。

40 步。
