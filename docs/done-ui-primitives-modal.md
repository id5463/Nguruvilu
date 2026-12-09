# 交付：`ui/src/components/Modal.tsx`

- **行数**：`I:\nguruvilu-v2\ui\src\components\Modal.tsx` 共 134 行，其中**代码 113 行**（算法：去掉空行和整行 `//` 注释后剩下的行数，上限 120）。只写了这一个文件。

- **验证**：`tsc --strict --noEmit` 干净；在 `tmp/` 下的一次性 jsdom 环境里跑了 **41 条真断言，全过**（跑完已删掉那 68MB 的脚手架，没往仓库留测试）。覆盖：
  - `role=dialog` + `aria-modal="true"`；有 `title` 时 `aria-labelledby` 指向标题，无 `title` 时退成 `aria-label`
  - Esc 关闭、点背景关闭、点面板内部不关（`mousedown` 比 `click` 先触发，拖选文字划到背景不会误关）
  - 打开时焦点进弹层（`[data-autofocus]` 优先，否则第一个可聚焦元素，都没有就聚焦面板本身）；关闭时还给原来的元素，原元素已从 DOM 移除也不抛错
  - Tab / Shift+Tab 在弹层内循环；`body` 滚动在打开期间锁住、关闭后还原
  - 嵌套弹层：Esc 只关最上层，两层都收起后滚动才解开
  - StrictMode 下双跑 effect 不漏监听、不重复压层

  **修掉一个真 bug**（写的时候就想着"先关下层再关上层"会发生什么，然后复现了它）：每层各自把 `body.overflow` 存成 `prevOverflow`，于是上层存到的是下层设的 `"hidden"`，两层都收起后页面滚动永久锁死。改成模块级 `savedOverflow` 只在最外层拿到锁时记一次、最后一层收起时还原；并加了一条断言钉住。

- **没做**：① 没配 `Modal.module.css`——总则要求原生 CSS Modules，但本任务边界只许写 `Modal.tsx`，所以样式用内联对象 + 一个 `<style>` 焦点环，配色走 `theme.ts` 的 `--bg/--fg/--border/--accent` 并带兜底值，等其他任务允许建 css 文件时应搬出去。② 没做进出场动画、没做右上角关闭按钮（会引入额外 DOM 和文案，超出本任务描述）。③ 没做 `aria-describedby` 和 focus 之外的屏幕阅读器隐藏（`aria-hidden` 打底内容）——那需要 `Layout`/`App` 配合，属别人的边界。④ 目前在仓库外验证：`ui/` 还没有 `package.json`/`node_modules`，等脚手架落地后应重跑一次 `tsc`。
