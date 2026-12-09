# UI 任务：主题 token

**先读 `I:\nguruvilu-v2\docs\ui-总则.md`。**

## 边界

**只写：ui/src/app/theme.ts**

## 代码上限

**150 行**（不含注释、空行）。

## 要实现

tokens({light, dark})、apply(theme)、system()。token 名：--bg --fg --muted --border --accent --danger --ok --code-bg。apply 写到 document.documentElement.style 并设 data-theme。跟随系统偏好，手动选过的记 localStorage。

## 交付

`docs/done-ui-app-theme.md` 三行：行数 / 验证 / 没做。

40 步。
