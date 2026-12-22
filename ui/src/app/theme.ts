export type Mode = 'light' | 'dark';
export type Choice = Mode | 'system';

export const NAMES = [
  '--bg',
  '--fg',
  '--muted',
  '--border',
  '--accent',
  '--danger',
  '--ok',
  '--code-bg',
  '--panel',
  '--hover',
  '--active',
  // 结构尺寸。颜色之外，包最可能想改的就是这几个：面板多宽、导轨多宽、圆角多大。
  '--shell-panel-w',
  '--shell-nav-w',
  '--radius-sm',
  '--radius-md',
  '--radius-lg',
  // 字体与动效（参考 dsh 的 ui-theme：字体栈里显式带中文，代码字体不写裸 monospace）
  '--font-text',
  '--font-code',
  '--ease',
  '--dur',
] as const;

export type TokenName = (typeof NAMES)[number];
export type Tokens = Record<TokenName, string>;
export type Theme = Record<Mode, Tokens>;
export type Overrides = { [M in Mode]?: Partial<Tokens> };

const BASE: Theme = {
  light: {
    '--bg': '#ffffff',
    '--fg': '#1a1c1f',
    // 对比度按 WCAG AA（4.5:1）挑的：原来的 muted/ok/danger 在 --panel 与 --code-bg
    // 上只有 3.7~4.4，浅色主题下小字号的元信息、成功标记、错误行读起来发灰。
    '--muted': '#5f6672',
    '--border': '#e3e6ea',
    '--accent': '#2f6feb',
    '--danger': '#c62f2f',
    '--ok': '#188049',
    '--code-bg': '#f5f6f8',
    '--panel': '#f7f8fa',
    '--hover': 'rgba(0,0,0,.045)',
    '--active': 'rgba(47,111,235,.12)',
    '--shell-panel-w': '820px',
    '--shell-nav-w': '196px',
    '--radius-sm': '8px',
    '--radius-md': '12px',
    '--radius-lg': '20px',
    '--font-text': "-apple-system, BlinkMacSystemFont, 'Segoe UI', 'PingFang SC', 'Hiragino Sans GB', 'Microsoft YaHei', 'Helvetica Neue', Helvetica, Arial, sans-serif",
    '--font-code': "'SF Mono', 'JetBrains Mono', 'Fira Code', Consolas, 'Liberation Mono', Menlo, Courier, 'PingFang SC', 'Microsoft YaHei'",
    '--ease': 'cubic-bezier(0.4, 0, 0.2, 1)',
    '--dur': '0.2s',
  },
  dark: {
    '--bg': '#16181c',
    '--fg': '#e6e8ea',
    '--muted': '#9aa2ad',
    // 暗色下的边框原来是很深的 #2a2e35：对 --bg(#16181c) 只有 1.30:1，对 --panel 1.24:1，
    // 肉眼几乎看不出边界（真机截图里「设置 / 管理」那排按钮像是没有框的散字）。
    // 浅色那边同一条界线是 1.25:1 却看着清楚 —— 因为白底上浅灰还差得出"淡线"，
    // 而深底上两条深色叠在一起只剩一片。抬到 #404a58：对 bg 1.98:1、对 panel 1.88:1，
    // 仍然比 --muted 弱（它只是分隔线，不该抢文字），但边界回来了。
    '--border': '#404a58',
    '--accent': '#6b9bff',
    '--danger': '#ff6b6b',
    '--ok': '#4ec98a',
    '--code-bg': '#1f2228',
    '--panel': '#1a1d22',
    '--hover': 'rgba(255,255,255,.06)',
    '--active': 'rgba(107,155,255,.16)',
    '--shell-panel-w': '820px',
    '--shell-nav-w': '196px',
    '--radius-sm': '8px',
    '--radius-md': '12px',
    '--radius-lg': '20px',
    '--font-text': "-apple-system, BlinkMacSystemFont, 'Segoe UI', 'PingFang SC', 'Hiragino Sans GB', 'Microsoft YaHei', 'Helvetica Neue', Helvetica, Arial, sans-serif",
    '--font-code': "'SF Mono', 'JetBrains Mono', 'Fira Code', Consolas, 'Liberation Mono', Menlo, Courier, 'PingFang SC', 'Microsoft YaHei'",
    '--ease': 'cubic-bezier(0.4, 0, 0.2, 1)',
    '--dur': '0.2s',
  },
};

const KEY = 'ngu.theme';
const QUERY = '(prefers-color-scheme: dark)';

// 每次都重建一份，避免调用方改了返回的表把默认配色改脏
export function tokens(over: Overrides = {}): Theme {
  const build = (mode: Mode): Tokens => {
    const set = { ...BASE[mode] };
    const patch = over[mode];
    if (patch) {
      for (const name of NAMES) {
        const value = patch[name];
        if (typeof value === 'string' && value.trim()) set[name] = value;
      }
    }
    return set;
  };
  return { light: build('light'), dark: build('dark') };
}

const DEFAULT: Theme = tokens();

function mq(): MediaQueryList | null {
  if (typeof window === 'undefined') return null;
  const want = window.matchMedia as Window['matchMedia'] | undefined;
  return want ? want.call(window, QUERY) : null;
}

function parse(raw: unknown): Choice | null {
  return raw === 'light' || raw === 'dark' || raw === 'system' ? raw : null;
}

export function stored(): Choice | null {
  try {
    return parse(localStorage.getItem(KEY));
  } catch {
    return null; // 隐私模式或禁用存储，退化成跟随系统
  }
}

function remember(choice: Choice): void {
  try {
    if (choice === 'system') localStorage.removeItem(KEY);
    else localStorage.setItem(KEY, choice);
  } catch {
    /* 存不了就算了，本次会话仍然生效 */
  }
}

export function system(handler: (mode: Mode) => void): () => void {
  const list = mq();
  if (!list) {
    handler('light');
    return () => {};
  }
  const pick = (): Mode => (list.matches ? 'dark' : 'light');
  const fire = (): void => handler(pick());
  if (typeof list.addEventListener === 'function') {
    list.addEventListener('change', fire);
    handler(pick());
    return () => list.removeEventListener('change', fire);
  }
  // 老 Safari 只有 addListener，没有 addEventListener
  const legacy = list as MediaQueryList & {
    addListener?: (fn: () => void) => void;
    removeListener?: (fn: () => void) => void;
  };
  legacy.addListener?.(fire);
  handler(pick());
  return () => legacy.removeListener?.(fire);
}

let detach: (() => void) | null = null;

// 两种调用都收：apply(主题表) 和 apply('dark', 主题表)，省得调用方记顺序
export function apply(first?: Choice | Theme, supplied?: Theme): Mode {
  const choice: Choice = typeof first === 'string' ? first : (stored() ?? 'system');
  const theme: Theme = (typeof first === 'object' ? first : supplied) ?? DEFAULT;
  detach?.();
  detach = null;
  const paint = (mode: Mode): void => {
    const root = document.documentElement;
    const set = theme[mode];
    // 写进一张固定 id 的 <style>，不是 documentElement 的 inline style。
    //
    // inline style 的优先级高于任何样式表 —— 一旦写在那里，包带的 theme.css 就
    // 永远盖不掉（实测：包把 --accent 设成绿色，页面上仍是壳的蓝色）。而"包能
    // 换掉整个外观"正是这套前端存在的理由。
    //
    // 壳先写这张 <style>（prepend 到 head 最前面），包的 <link> 后插进 head，
    // 同优先级下后者胜 —— 这就是包该有的位置。
    let sheet = document.getElementById('ngu-theme') as HTMLStyleElement | null;
    if (sheet === null) {
      sheet = document.createElement('style');
      sheet.id = 'ngu-theme';
      document.head.prepend(sheet);
    }
    const vars = NAMES.map((name) => `${name}:${set[name]};`).join('');
    sheet.textContent = `:root{color-scheme:${mode};${vars}}`
      + `body{font-family:var(--font-text);}`
      + `code,pre,kbd,samp{font-family:var(--font-code);}`
      // 表单控件默认不继承字体：textarea / input / button 里会冒出系统默认的 Arial，
      // 在中文正文中间看着像另一个程序。整份文档统一一次，省得每个组件各写一遍。
      + `button,input,textarea,select{font:inherit;}`
      // 兜底焦点环。组件自己写了 :focus-visible 的地方用组件那句，但输入框之类
      // 常见控件没有声明时，浏览器默认环在深色主题里几乎看不见 —— 键盘用户就找不到自己。
      + `:where(a,button,input,textarea,select,[tabindex]):focus-visible{outline:2px solid var(--accent);outline-offset:2px;}`
      + `button,a{transition:color var(--dur) var(--ease),background var(--dur) var(--ease),border-color var(--dur) var(--ease),opacity var(--dur) var(--ease);}`
      // 细滚动条：颜色跟主题走，不抢注意力；Firefox 走 scrollbar-color，
      // WebKit 走 ::-webkit-scrollbar。
      + `*{scrollbar-width:thin;scrollbar-color:var(--border) transparent;}`
      + `::-webkit-scrollbar{width:10px;height:10px;}`
      + `::-webkit-scrollbar-thumb{background:var(--border);border-radius:6px;border:3px solid transparent;background-clip:content-box;}`
      + `::-webkit-scrollbar-thumb:hover{background:var(--muted);background-clip:content-box;}`
      + `::-webkit-scrollbar-track{background:transparent;}`
      + `@media (prefers-reduced-motion: reduce){*{animation-duration:.001ms !important;transition-duration:.001ms !important;}}`;
    root.dataset.theme = mode;
    root.style.colorScheme = mode; // 让原生滚动条、控件跟着变
  };
  let active: Mode = 'light';
  const track = (mode: Mode): void => {
    active = mode;
    paint(mode);
  };
  if (choice === 'system') detach = system(track);
  else track(choice);
  remember(choice);
  return active;
}

export function current(): Choice {
  return stored() ?? 'system';
}

export default { tokens, apply, system, stored, current, NAMES };
