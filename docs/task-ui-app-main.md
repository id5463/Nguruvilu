# UI 任务：应用根

**先读 `I:\nguruvilu-v2\docs\ui-总则.md`。**

## 边界

**只写：ui/src/app/App.tsx**

## 代码上限

**180 行**（不含注释、空行）。

## 要实现

App()。组装 Layout + Sidebar + ChatStream + Composer。用 useReducer + services/events.ts 的 reduce 持有 ChatState。useEffect 里 connect SSE，卸载时断开。发送调 services/api.ts 的 prompt。这是唯一持有状态的组件。

## 交付

`docs/done-ui-app-main.md` 三行：行数 / 验证 / 没做。

40 步。
