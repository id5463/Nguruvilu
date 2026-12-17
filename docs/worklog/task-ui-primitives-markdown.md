# UI 任务：Markdown 渲染

**先读 `I:\nguruvilu-v2\docs\ui-总则.md`。**

## 边界

**只写：ui/src/components/Markdown.tsx**

## 代码上限

**180 行**（不含注释、空行）。

## 要实现

Markdown({text})。支持代码块（带语言标签和复制按钮）、行内代码、粗斜体、链接、列表、标题、表格。不做代码高亮（引库太重），用等宽字体。必须防注入：不用 dangerouslySetInnerHTML。

## 交付

`docs/done-ui-primitives-markdown.md` 三行：行数 / 验证 / 没做。

40 步。
