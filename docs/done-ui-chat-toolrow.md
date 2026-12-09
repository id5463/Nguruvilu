行数：`ui/src/components/ToolRow.tsx` 114 行代码（138 行含注释空行），未超 120；只改这一个文件，没碰 `types.ts`（直接复用已有的 `ToolCall`，其 `ok?: boolean` 缺省即"运行中"）。

验证：`tsc --noEmit --strict --exactOptionalPropertyTypes --noUncheckedIndexedAccess --noUnusedLocals` 零报错（React 18.3 + TS 5.9 真实类型，非桩）；再用 `jsdom` + `react-dom/client` 真渲染跑 45 项断言全通过——三态渲染（转圈/✓ + `220ms`/✗ + "报错"）、`ok:true` 但 `body:''` 仍判成功而非运行中、点击展开收起、`aria-expanded`/`aria-label` 随状态与展开变化、多行展开互不牵连、空 args 显示「（无参数）」、超长输出掐头留尾（保住末尾报错）并标注省略字数、循环引用 args 不抛异常、样式表只注入一份、`prefers-reduced-motion` 有兜底。

没做：没在真浏览器/Vite 里看像素效果（`ui/` 还没有 package.json，是 jsdom 桩）；工具行没做行内高亮/折叠单段 stdout、没做"复制输出"按钮、没做 ANSI 颜色解析；转圈动画的 keyframes 只能靠模块级注入的 `<style>`（目录约定不配 `.module.css`），若后续统一改为全局样式表可删掉这段副作用。
