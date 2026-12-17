# UI 任务：消息流

**先读 `I:\nguruvilu-v2\docs\ui-总则.md`。**

## 边界

**只写：ui/src/components/ChatStream.tsx**

## 代码上限

**180 行**（不含注释、空行）。

## 要实现

ChatStream({messages, running, onBranch})。滚动容器：新内容到达时只在已经贴底时才自动滚到底（用户往上翻时不许拽回来）。空状态显示提示。

## 交付

`docs/done-ui-chat-stream.md` 三行：行数 / 验证 / 没做。

40 步。
