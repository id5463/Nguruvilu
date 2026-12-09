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

seed();

try {
  apply();
} catch (error) {
  // 主题选不出来不该让整个界面打不开：上面那份样式表已经能看。
  console.error('[theme] apply 失败，用默认配色', error);
  document.documentElement.dataset.theme = 'light';
}

const root = document.getElementById('root');
if (root === null) {
  throw new Error('index.html 里没有 #root');
}
createRoot(root).render(<App />);
