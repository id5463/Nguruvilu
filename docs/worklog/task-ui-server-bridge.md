# UI 任务：内核→HTTP 事件桥

**先读 `I:\nguruvilu-v2\docs\ui-总则.md`。**

## 边界

**只写：lua/server/bridge.lua**

## 代码上限

**150 行**（不含注释、空行）。

## 要实现

bridge.start({host, port})、bridge.emit(event)。把内核事件排进队列，让 host.http 按序写给 SSE 客户端。不许阻塞内核：队列满了丢最旧的并记一条 error 事件。

## 交付

`docs/done-ui-server-bridge.md` 三行：行数 / 验证 / 没做。

40 步。
