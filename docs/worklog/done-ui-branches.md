行数: 代码 98 / 注释 14（不含空行；`grep -vE "^$|^//|^/\*|^\*"` 计）。总 121 行，上限 130。

验证: `ui/` 里还没有 package.json / tsconfig.json（不是本票），所以用 Cursor 自带的 tsc 5.9.2 单文件严格检查 —— `strict` + `noUncheckedIndexedAccess` + `exactOptionalPropertyTypes` + `noUnusedLocals`，0 错误。行为验证是仓库外的临时脚本（仓库里只多 `branches.ts` 一个文件），转译后跑 25 条断言 + 5 条边界，全过：线性老数据全可见且字段不被污染、`versions` 的 ids/index、从 `u1` 分支出 `a2` 后 `a1` 与其后续 `u2` 都保留、切回 `a1` 恢复它自己选中的 `u2` 而不是 `a2`、三分支时 index=2、`parentId=null` 另起根且旧根可切回、非当前路径节点的兄弟不许切（原样返回同一引用）、不存在的 id 原样返回、空 `newOnes` 不炸、`parentId: undefined` 占位不算分支、断链不抛、`a→b→a` 环能终止。

没做: 1) 没搬 chat-demo 的 `normalizeSession`/`Session.rootMessageId` —— 任务签名只给 `messages` 数组，根的"当前选择"改用"数组里最后一个根为当前根"表达（新建分支追加在末尾天然成为当前根，切旧根时把它挪到末尾），日后接 `Session` 若要显式存根指针得改这里。2) 没搬 `buildMessageVersions` 那次遍历 + 失败即复用旧对象的缓存（chat-demo 用它避免流式正文更新时重绘历史消息）—— 任务只要 `versions(messages,id)` 单条查询，整张 Map 的复用留给接线方 `useMemo`。3) 没写测试文件（总则要求不写测试），没跑过真实会话数据，没做任何 React 组件接线（属别的票）。
