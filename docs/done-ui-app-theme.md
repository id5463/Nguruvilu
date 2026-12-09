行数：`ui/src/app/theme.ts` 125 行代码（144 行含注释空行），未超 150；导出 `tokens` `apply` `system` `stored` `current` `NAMES`，八个 token 两套配色齐全。
验证：`tsc --noEmit --strict --lib es2020,dom` 零报错；`node tmp/theme-check/check.ts` 用假 `document`／`localStorage`／`matchMedia` 实跑 35 项全通过（覆盖生效、清空系统切换、data-theme、localStorage 记忆与垃圾值、无 matchMedia 降级、`apply(theme)` 与 `apply('dark')` 两种调用）。
没做：没在真浏览器里看效果（本机无 Vite/node_modules，DOM 是桩）；没写 `index.html` 首屏防闪烁的内联脚本（不属本文件）；没做 token 之外的组件级样式。
