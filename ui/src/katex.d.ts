// KaTeX 没带自己的 .d.ts（0.16.x 的 package.json 没有 types 字段），这里只声明用到的形状。
// 用到的只有 renderToString；选项字段按官方文档挑常用的几项，其余可选项不写也不影响调用。
declare module 'katex' {
  interface KatexOptions {
    displayMode?: boolean;
    throwOnError?: boolean;
    strict?: boolean | string | 'ignore' | 'warn' | 'error';
    trust?: boolean;
    output?: 'html' | 'mathml' | 'htmlAndMathml';
    errorColor?: string;
    macros?: Record<string, string>;
  }
  function renderToString(tex: string, options?: KatexOptions): string;
  const katex: { renderToString: typeof renderToString };
  export default katex;
}
