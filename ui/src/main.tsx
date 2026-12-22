import 'katex/dist/katex.min.css';
import { createRoot } from 'react-dom/client';
import App from './app/App';
import { apply, tokens } from './app/theme';

// 变量先写进一份静态样式表。
//
// `apply()` 用 `documentElement.style.setProperty` 写同一批变量，但那条路要靠
// 一段 JS 成功跑完；只要中间任何一个环节抛错，页面就带着未定义的颜色渲染出来
// ——白底配白字，看起来就像黑屏。先落一份样式表，`apply()` 再按用户选择覆盖，
// 最坏的退路是"配色不对"而不是"什么都看不见"。
function seed() {
  const theme = tokens();
  const rules = (['light', 'dark'] as const)
    .map((mode) => {
      const body = Object.entries(theme[mode])
        .map(([name, value]) => `${name}:${value}`)
        .join(';');
      return `[data-theme="${mode}"]{${body}}`;
    })
    .join('');

  const style = document.createElement('style');
  style.id = 'ngu-theme';
  // 没有 data-theme 时按浅色走：一处没匹配上的样式总比一片空白好。
  style.textContent = `:root{${Object.entries(theme.light)
    .map(([name, value]) => `${name}:${value}`)
    .join(';')}}${rules}`;
  document.head.appendChild(style);
}

// 全局重置。
//
// 没有它：`body` 的默认 8px margin 会在页面四周留一圈透明缝，而 WebView2 的底色
// 从缝里透出来 —— 实测就是窗口左边那条黑带。高度也因此差 16px，输入框正好贴在
// 视口最后一个像素上。
function reset(): void {
  const style = document.createElement('style');
  style.id = 'ngu-reset';
  style.textContent = [
    'html,body,#root{margin:0;padding:0;height:100%;}',
    'body{background:var(--bg,#fff);color:var(--fg,#1a1c1f);' +
      '-webkit-font-smoothing:antialiased;' +
      'font-family:system-ui,-apple-system,"Segoe UI","Microsoft YaHei",sans-serif;}',
    '*,*::before,*::after{box-sizing:border-box;}',
    '::selection{background:var(--active,rgba(47,111,235,.18));}',
    // 细滚动条：默认的滚动条在浅色主题里又宽又重
    '*::-webkit-scrollbar{width:10px;height:10px;}',
    '*::-webkit-scrollbar-thumb{background:var(--border,#e3e6ea);border-radius:999px;' +
      'border:2px solid transparent;background-clip:content-box;}',
    '*::-webkit-scrollbar-thumb:hover{background:var(--muted,#6b7280);' +
      'border:2px solid transparent;background-clip:content-box;}',
    '*::-webkit-scrollbar-track{background:transparent;}',
  ].join('');
  document.head.appendChild(style);
}

reset();
seed();

try {
  apply();
} catch (error) {
  // 主题选不出来不该让整个界面打不开：上面那份样式表已经能看。
  console.error('[theme] apply 失败，用默认配色', error);
  document.documentElement.dataset.theme = 'light';
}

// 启动期错误（挂载前这一段）要留下一句人话，而不是白屏。
//
// index.html 里已经有一层 window.onerror / unhandledrejection 兜底，但它只认得
// `#ngu-boot` 那个占位节点 —— 一旦 createRoot 挂上去，占位被清掉，它就不再动界面。
// 所以这里补的是"挂载这一步自己抛了"这类错：DOM 里没有 #root（dist 与 html 不配套）、
// 或者 render 立刻抛。挂上之后运行期的错照旧走 React 的边界 / console，不在这里吞。
function bail(what: string, error: unknown): void {
  const text = error instanceof Error ? error.message : String(error);
  console.error(`[boot] ${what}`, error);
  const host = document.getElementById('root') ?? document.body;
  host.textContent = '';
  const box = document.createElement('div');
  box.setAttribute('role', 'alert');
  box.style.cssText = [
    'padding:24px', 'font:13px/1.7 system-ui,sans-serif', 'white-space:pre-wrap',
    'word-break:break-word', 'color:var(--danger,#d33a3a)',
  ].join(';');
  box.textContent = `${what}：${text}\n\n刷新一次；若一直如此，多半是界面文件与内核版本不配套`
    + `（重新构建 ui/dist，或删掉 exe 旁边的 ui/ 让它用内嵌那份）。`;
  host.appendChild(box);
}

const root = document.getElementById('root');
if (root === null) {
  // 以前这里直接 throw：页面上什么都没有，用户只看到白屏 + 控制台里一行
  // "index.html 里没有 #root"，而那句提示恰恰不在页面上。
  bail('index.html 里没有 #root', new Error('界面没地方挂载'));
} else {
  try {
    createRoot(root).render(<App />);
  } catch (error) {
    bail('界面挂载失败', error);
  }
}
