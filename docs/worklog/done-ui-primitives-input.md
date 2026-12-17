行数：ui/src/components/Input.tsx 80 行（不含注释/空行，上限 100）；单行 input 与 textarea 共用同一套 props/焦点环，textarea 用 useLayoutEffect 量 scrollHeight，按 6 行封顶后转内部滚动。
验证：tsc 5.5.4 strict + noUnusedLocals 对 Input.tsx 与三个用例 JSX 零报错；jsdom + react-dom 18 实跑，确认 Enter 提交（preventDefault）、Shift+Enter 不提交、输入法选字 Enter 不提交、onChange 回传、7 行内容高度锁在 138px（6 行 + padding + border）且 overflowY=auto、2 行高度 60px 且 overflowY=hidden、聚焦出现 outline 焦点环、失焦清除。
没做：没配 Input.module.css（样式写在组件内，token 取自 --bg/--fg/--border/--accent）；未做 maxLength/aria-label/autoFocus 等透传 props，未处理 Shift+Enter 在单行 input 上无换行可插的情况（按约定单行本来就不换行）。
