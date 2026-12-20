// CSS Modules are typed loosely on purpose: the class names are generated at
// build time, and a per-file declaration would have to be regenerated on every
// edit. `styles.anything` being `string | undefined` catches real mistakes
// (using the object where a string is expected) without the maintenance.
// 普通 CSS 的副作用导入（如 katex/dist/katex.min.css）：Vite 打包成独立样式，TS 只需要认识这个模块。
declare module '*.css';
declare module '*.module.css' {
  const classes: Record<string, string | undefined>;
  export default classes;
}
