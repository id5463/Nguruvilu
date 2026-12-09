# UI 任务：消息分支

**先读 `I:\nguruvilu-v2\docs\ui-总则.md`。**

## 边界

**只写：ui/src/services/branches.ts**

## 代码上限

**130 行**（不含注释、空行）。

## 要实现

visible(messages)、versions(messages,id)、select(messages,id)、branch(messages,parentId,newOnes)。模型：每条有 parentId，父亲的 selectedChildId 指向当前选中的孩子。照 I:/chat-demo/src/services/chat/branches.ts（117 行）做。

## 交付

`docs/done-ui-branches.md` 三行：行数 / 验证 / 没做。

40 步。
