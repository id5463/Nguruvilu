import type { Part } from '../types';
import { useMemo, useCallback, useEffect, useReducer, useRef, useState } from 'react';
import type { CSSProperties } from 'react';
import type { ChatMessage, ChatState, Ev, Session, SessionRead } from '../types';
import Layout from '../components/Layout';
import { Sidebar } from '../components/Sidebar';
import ChatStream from '../components/ChatStream';
import Composer from '../components/Composer';
import {
  base, cancel, forkSession, openSession, prompt, sessions as listSessions,
  listAgents, agentLog, isTimeout, type AgentRow,
} from '../services/api';
import { connect } from '../services/sse';
import type { LinkState } from '../services/sse';
import { initial, reduce as applyEvent } from '../services/events';
import { visible } from '../services/branches';
import { Slot } from '../components/Slot';
import { loadPackUi } from '../services/packui';
import { Settings } from '../components/Settings';
import { has as hasSlot, subscribe as onSlot } from '../services/slots';
import { apply as applyTheme } from './theme';

/** 内核事件之外，界面自己要做的事：放一条用户消息、换会话、截断重写。 */
type Action =
  | { t: 'ev'; ev: Ev } | { t: 'say'; id: string; text: string }
  | { t: 'session'; session: string } | { t: 'load'; session: string; messages: ChatMessage[]; running?: boolean }
  | { t: 'cut'; id: string } | { t: 'fail'; message: string }
  | { t: 'idle' } | { t: 'reset' };

const COLUMN: CSSProperties = { width: '100%', maxWidth: 820, boxSizing: 'border-box', margin: '0 auto' };

const EMBEDDED_CSS = `
  html[data-embedded] .nv-layout { grid-template-columns: minmax(0,1fr); grid-template-areas: "bar" "main"; }
  html[data-embedded] .nv-sidebar, html[data-embedded] .nv-details { display: none; }
  html[data-embedded] .nv-bar .nv-toggle { display: none; }
  /* 走廊按边算，左右各一份。
     以前这里只有一条 \`padding: 0 var(--ngu-side-pad,190px)\`，而 --ngu-side-pad 是
     **两块面板加起来**的宽度（190+190=380）—— padding 一写就是左右各 380，共 760px。
     1200px 的窗口里正文只剩 440px、1000px 里只剩 240px，长行被折成一两个字一行；
     900px 以下靠下面的媒体查询救，所以只有"中等宽度"看着最惨。 */
  html[data-embedded] .nv-main {
    padding-left: var(--ngu-pad-left, 190px);
    padding-right: var(--ngu-pad-right, 190px);
  }
  /* 面板的**盒子**用类名而不是 inline display:flex：inline 的优先级比任何样式表都高，
     于是下面那条窄屏规则只能靠 !important 硬压。改成类名后，窄屏就是一条普通规则。 */
  html[data-embedded] .nv-panel { display: flex; flex-direction: column; }
  /* 窄屏（手机/窄窗）：面板本来按 172px（展开）压在正文上，面板加走廊比屏幕还宽 ——
     实测手机截图只剩「子代理 / 轨迹」两列、对话看不见。以前这里直接
     display: none（以前）：手机上就再也打不开子代理与工具轨迹（没有替代入口）。
     改成跟桌面收起态一样的**竖轨**：窄屏下宽 30px、永远在（点它展开成 172px 浮层，
     点 ⟨ 收起）。正文走廊按 40px 计，390px 屏上正文仍有约 310px。 */
  @media (max-width: 900px) {
    html[data-embedded] .nv-panel { width: 30px !important; top: 52px !important; bottom: 70px !important; }
    html[data-embedded] .nv-panel[data-open="1"] { width: 172px !important; z-index: 30; box-shadow: 0 6px 24px rgba(0,0,0,.18); }
    html[data-embedded] .nv-main { padding-left: 40px; padding-right: 40px; }
    html[data-embedded] .nv-bar { padding: 0 10px; }
    html[data-embedded] .nv-bar .nv-title { min-width: 0; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
    html[data-embedded] .nv-bar .nv-crumb { flex: 1 1 auto; min-width: 0; }
  }
`;
// 面板盒子：左右由位置定，宽由开合定。**整块**是一个 flex 纵向容器 ——
// 展开时是 头 + 内容；收起时只有一条竖轨（整条可点）。
// 这里不写 display：见 EMBEDDED_CSS 里 .nv-panel 那段（inline 样式压不住媒体查询）。
// 展开宽 188 而不是 172：172 里扣掉 2px 边框 + 16px 内边距只剩 154，而一行要装
// 「图标 + 名字 + 状态」—— 名字是长英文 id，状态是中文短语，两样在 154px 里挤不下
// （实测：状态被折成「已停/（没退/出码）」三行竖排）。188 给出 170 的可用宽度，
// 再把状态写成短的（长解释放 title），两边就都放得下了。
const PANEL_W_OPEN = 188;
const PANEL_W_RAIL = 34;
const panelBox = (side: 'left' | 'right', open: boolean): CSSProperties => ({
  position: 'fixed',
  top: 52,
  bottom: 70,
  [side]: 10,
  width: open ? PANEL_W_OPEN : PANEL_W_RAIL,
  flexDirection: 'column',
  overflow: 'hidden',
  border: '1px solid var(--border,#e4e4e7)',
  borderRadius: 10,
  background: 'color-mix(in srgb, var(--bg,#fff) 92%, transparent)',
  zIndex: 5,
} as CSSProperties);
// 面板内部的那几格样式。用 `satisfies` 而不是 `Record<string, CSSProperties>`：
// 后者允许任意键名，写了不存在的键编译期一声不响、渲染时就是 undefined ——
// `PANEL.name` / `PANEL.meta` / `PANEL.empty` 三格以前正是这样丢的：长名字不截断、
// 状态不灰、空态没留白。
const PANEL = {
  head: { display: 'flex', alignItems: 'center', gap: 6, padding: '6px 8px',
          borderBottom: '1px solid var(--border,#e4e4e7)', fontSize: 12, fontWeight: 600,
          color: 'var(--fg,#18181b)', flex: 'none' },
  fold: { border: 'none', background: 'transparent', cursor: 'pointer', padding: '0 2px',
          color: 'var(--muted,#6b7280)', fontSize: 13, lineHeight: 1, marginLeft: 'auto' },
  body: { flex: 1, minHeight: 0, overflowY: 'auto', padding: '6px 8px' },
  empty: { color: 'var(--muted,#6b7280)', fontSize: 12, lineHeight: 1.6, padding: '4px 2px' },
  rail: { flex: 1, width: '100%', border: 'none', background: 'transparent', cursor: 'pointer',
          display: 'flex', flexDirection: 'column', alignItems: 'center', justifyContent: 'flex-start',
          gap: 6, padding: '10px 0', color: 'var(--fg,#18181b)', font: 'inherit' },
  railText: { writingMode: 'vertical-rl', fontSize: 12, letterSpacing: '.08em' },
  railBadge: { fontSize: 11, color: 'var(--muted,#6b7280)' },
  // alignItems: center（原来是 baseline）：这一行现在固定单行、状态不折，
  // 图标是圆点/叉/勾，跟中文名字用基线对齐会把圆点顶到文字上方。
  rowBtn: { display: 'flex', gap: 6, alignItems: 'center', width: '100%', minWidth: 0, padding: '3px 0',
            border: 'none', background: 'transparent', cursor: 'pointer', font: 'inherit',
            color: 'var(--fg,#18181b)', textAlign: 'left' },
  // 名字占了剩余宽度：minWidth:0 + ellipsis 才能在窄面板里收住
  // （flex 子项的 min-width 默认是内容宽，不写这行长工具名会把整行撑出去）。
  // minWidth: 48 是下限：长英文 id 挤到最后至少要留下半截可认（48px ≈ 4~5 个中文字宽），
  // 否则名字被压没了，这一行看起来就只剩状态，反而不知道是哪只子代理。
  name: { flex: '1 1 auto', minWidth: 48, overflow: 'hidden', textOverflow: 'ellipsis', whiteSpace: 'nowrap' },
  // flex:none + nowrap：状态这一格**不许**参与收缩也不许折行 —— 少了这两条，
  // 长名字会把状态挤成「已停/（没退/出码）」的竖排（视觉 QA 缺陷 6）。
  meta: { flex: 'none', fontSize: 11, color: 'var(--muted,#6b7280)',
          fontVariantNumeric: 'tabular-nums', whiteSpace: 'nowrap' },
  detail: { margin: '2px 0 6px 10px', padding: '4px 6px', borderLeft: '2px solid var(--border,#e4e4e7)' },
  kv: { color: 'var(--muted,#6b7280)', fontSize: 11, marginTop: 2 },
  pre: { margin: '2px 0 4px', padding: 6, borderRadius: 6, background: 'var(--code-bg,#f5f6f8)',
         fontSize: 11, lineHeight: 1.45, maxHeight: 260, overflow: 'auto', whiteSpace: 'pre-wrap',
         wordBreak: 'break-word' },
} satisfies Record<string, CSSProperties>;
const S: Record<'banner' | 'error' | 'errorWrap' | 'composer' | 'build' | 'tools' | 'gear' | 'action', CSSProperties> = {
  // 断线提示：以前是 code-bg 上一行灰字，颜色和"普通信息条"一样，看着像装饰。
  // 断线是"你现在说的话可能发不出去"的级别，得有颜色；用 danger 的 12% 淡底 + danger 字，
  // 仍然全部走主题变量，切主题跟着走。
  banner: {
    flex: 'none', padding: '6px 16px', fontSize: 12.5, textAlign: 'center',
    color: 'var(--danger,#c62f2f)',
    background: 'color-mix(in srgb, var(--danger,#c62f2f) 12%, transparent)',
    borderBottom: '1px solid color-mix(in srgb, var(--danger,#c62f2f) 35%, transparent)',
  },
  // 错误条和输入框同宽同留白：它是"这一轮怎么失败了"，要和正文列对齐，
  // 否则在 390px 的屏上它左右顶到边、正文却有 16px 缩进，看着像另一个东西。
  errorWrap: { ...COLUMN, flex: 'none', padding: '0 16px' },
  error: {
    margin: '0 0 8px', padding: '8px 12px', fontSize: 13, lineHeight: 1.6,
    whiteSpace: 'pre-wrap', overflowWrap: 'anywhere', boxSizing: 'border-box',
    borderRadius: 8, color: 'var(--danger,#c62f2f)',
    border: '1px solid color-mix(in srgb, var(--danger,#c62f2f) 45%, transparent)',
    background: 'color-mix(in srgb, var(--danger,#c62f2f) 8%, transparent)',
  },
  composer: { flexShrink: 0, ...COLUMN, flex: 'none', padding: '0 16px 16px' },
  // 侧栏最底下那一行小字：这一份是谁、什么时候编的、home 在哪。
  tools: { flex: 'none', padding: '10px 12px 4px', display: 'flex', gap: 6 },
  // 顶栏按钮：muted 色在浅色主题里对 --bg 只有 4.5:1，字号又是 12px，
  // 加上"设置"是个要人找得到的东西 —— 用正文色 + hover 才亮，才看得见它是可点的。
  action: {
    display: 'inline-flex', alignItems: 'center', gap: 5, padding: '4px 10px',
    fontSize: 12, borderRadius: 8, cursor: 'pointer', whiteSpace: 'nowrap',
    border: '1px solid var(--border,#e3e6ea)', background: 'transparent', color: 'var(--fg,#1a1c1f)',
  },
  gear: {
    padding: '4px 10px', fontSize: 12, borderRadius: 8, cursor: 'pointer',
    border: '1px solid var(--border,#e3e6ea)', background: 'transparent', color: 'var(--muted,#6b7280)',
  },
  build: {
    flex: 'none', marginTop: 'auto', padding: '8px 12px', fontSize: 10.5, lineHeight: 1.5,
    color: 'var(--muted,#6b7280)', borderTop: '1px solid var(--border,#e3e6ea)',
    wordBreak: 'break-all',
  },
};

// 等太久（`api.ts` 的 TimeoutError）与"服务端说不"要分开说：前者是"后端可能没在跑
// 或这一步太慢"（可以重试/看状态），后者是"它明确拒绝了你"。以前一律只印 message，
// 两种长得一样。`isTimeout` 是 api.ts 早就导出的判据，这里第一次用上。
const reasonOf = (e: unknown): string => {
  const message = e instanceof Error ? e.message : String(e);
  if (isTimeout(e)) return `等太久：${message}`;
  return message;
};

/**
 * 这一份是哪个程序、什么时候编的、home 在哪。
 *
 * 界面自己报身份，是为了不再出现"你跑的不是我修的那一份"这种对外面看不见的错位。
 * 它失败也只是少一行字，不该挡住任何东西。
 */
function Build() {
  const [info, setInfo] = useState<string>('读取中…');
  useEffect(() => {
    fetch(base() + '/api/version', { cache: 'no-store' })
      .then((response) => response.json())
      .then((body: { version?: string; exe_built_unix?: number; home?: string; pid?: number }) => {
        const when = body.exe_built_unix
          ? new Date(body.exe_built_unix * 1000).toLocaleString('zh-CN', { hour12: false })
          : '未知';
        setInfo(`v${body.version ?? '?'} · 编译 ${when} · pid ${body.pid ?? '?'} · home ${body.home ?? '?'}`);
      })
      .catch(() => setInfo('/api/version 读不到 —— 后端可能是旧的一份'));
  }, []);
  return <div style={S.build} title={info}>{info}</div>;
}

// 本地消息也要有稳定 id：分支服务和 React 的 key 都靠它
let seq = 0;
const uid = (): string => `local-${Date.now().toString(36)}-${(seq += 1).toString(36)}`;

const argsOf = (raw: string | undefined): Record<string, unknown> => {
  try {
    const parsed: unknown = JSON.parse(raw ?? '{}');
    return typeof parsed === 'object' && parsed !== null ? (parsed as Record<string, unknown>) : {};
  } catch { return {}; }
};

/** 内核 JSONL 的一条 → 界面的一条。tool 消息不单独成气泡，正文回填给发起它的那次调用。 */
const hydrate = (read: SessionRead): ChatMessage[] => {
  const body = new Map<string, string>();
  for (const one of read.messages) {
    if (one.role === 'tool' && one.tool_call_id) body.set(one.tool_call_id, one.content ?? '');
  }
  return read.messages.flatMap((one, index) => {
    if (one.role === 'tool') return [];
    const tools = (one.tool_calls ?? []).map((call) => ({ id: call.id, name: call.name,
      args: argsOf(call.arguments), ok: true, body: body.get(call.id) ?? '' }));
    const role = one.role === 'assistant' ? 'assistant' as const : one.role === 'user' ? 'user' as const : 'system' as const;
    // 历史里的思考（内核现在会存 reasoning）：按 [思考, 正文, 工具…] 还原成片段，
    // 这样重新打开老会话也能看到当时的思考块。
    const reasoning = typeof one.reasoning === 'string' ? one.reasoning : '';
    const parts: Part[] = [];
    if (reasoning !== '') parts.push({ kind: 'thinking', text: reasoning });
    if ((one.content ?? '') !== '') parts.push({ kind: 'text', text: one.content ?? '' });
    for (const call of tools) parts.push({ kind: 'tool', id: call.id });
    return [{ id: one.id || `hist-${(read.from ?? 1) + index}`, role, text: one.content ?? '', tools,
      parts: parts.length > 0 ? parts : undefined,
      thinking: reasoning !== '' ? reasoning : undefined }];
  });
};

const run = (state: ChatState, action: Action): ChatState => {
  switch (action.t) {
    case 'ev': return applyEvent(state, action.ev);
    // 先把用户那句话放上去，网络再慢也有反应；reduce 靠它把两轮 assistant 隔开
    case 'say':
      return { ...state, error: undefined, running: true,
        messages: [...state.messages, { id: action.id, role: 'user', text: action.text }] };
    case 'session':
      return state.session === action.session ? state : { ...state, session: action.session };
    // 切回一个还在跑的对话时，界面要知道它还在跑 —— 以前 load 无条件把 running
    // 设成 false，于是「切一下再切回来」看着就像工作被终止了（用户报的正是这个）。
    case 'load': return { session: action.session, messages: action.messages, running: action.running === true };
    case 'cut': {
      const at = state.messages.findIndex((message) => message.id === action.id);
      if (at < 0) return state;
      return { ...state, messages: state.messages.slice(0, at + 1), running: false, error: undefined };
    }
    case 'fail': return { ...state, running: false, error: action.message };
    case 'idle': return state.running ? { ...state, running: false } : state;
    default: return initial();
  }
};

export function App() {
  const [state, dispatch] = useReducer(run, undefined, initial);
  const [list, setList] = useState<Session[]>([]);
  const [link, setLink] = useState<LinkState>('open');
  // 壳把隐藏的标签当作"离场"：它停 SSE（每个 iframe 一条长连接，HTTP/1.1 一个
  // 主机只有 6 条），切回来再连。见 host/shell.html 的 MAX_FRAMES / tell。
  const [linkOn, setLinkOn] = useState(true);
  // 换一条 SSE 连接（发消息之后用：入口为这个对话起了工作进程，事件流要从它那里读）。
  const [linkKey, setLinkKey] = useState(0);
  const hiddenRef = useRef(false);
  // SSE 回调读不到下一帧的 state，当前会话 id 必须同步可见
  const active = useRef('');
  // 当前清单的引用：认领 session.start 时要排除"清单里已有的会话"（那是别人的）。
  // 这个页面是壳里的 iframe（/c/<会话>/）吗？是的话：
  //   · 会话列表归壳管 —— 这里那列隐藏（不然一个页面里有两列会话列表）
  //   · 左右各开一个面板：左边子代理，右边轨迹
  // 两个侧边面板的开合（记住选择，重开还是那样）。收起就是一条窄轨 —— dsh 的侧栏也是
  // 折叠成 56px 轨道的做法。
  // 读 localStorage 会抛（隐私模式 / 被策略禁掉）：以前这一抛直接把整个 App 渲染炸了，
  // 页面白屏。存得住就记住，存不住就用默认（全展开）。
  const [leftOpen, setLeftOpen] = useState(() => {
    try { return localStorage.getItem('ngu.panel.left') !== '0'; } catch { return true; }
  });
  const [rightOpen, setRightOpen] = useState(() => {
    try { return localStorage.getItem('ngu.panel.right') !== '0'; } catch { return true; }
  });
  // 窄屏（≤900px）的展开态是**另一份**，不复用上面那两个持久化的桌面态。
  //
  // 为什么必须分开：上面两个是"桌面习惯"，存进 localStorage 就是 1/1。窄屏下
  // 一旦也按它渲染，两块 172px 的浮层在 390px 的屏上互相盖住还压着正文
  // （真 Chrome 实测：两块都 width:172、都在屏内 —— 对话整个看不见）。
  // 窄屏的语义应该是：默认只有 30px 竖轨，点哪边就展开哪边，同一时刻只开一个。
  const [narrowOpen, setNarrowOpen] = useState<'left' | 'right' | null>(null);
  const [narrow, setNarrow] = useState(() => typeof window !== 'undefined'
    && typeof window.matchMedia === 'function' && window.matchMedia('(max-width: 900px)').matches);
  useEffect(() => {
    if (typeof window === 'undefined' || typeof window.matchMedia !== 'function') return undefined;
    const mq = window.matchMedia('(max-width: 900px)');
    const sync = () => setNarrow(mq.matches);
    sync();
    // addEventListener('change') 在老 Safari 上没有 —— 有 addListener 就用它。
    if (typeof mq.addEventListener === 'function') { mq.addEventListener('change', sync); return () => mq.removeEventListener('change', sync); }
    mq.addListener(sync);
    return () => mq.removeListener(sync);
  }, []);
  // 窄屏切到宽屏时把浮层收掉，免得浮层的开合带到桌面上变成"两边都开着"
  useEffect(() => { if (!narrow) setNarrowOpen(null); }, [narrow]);
  // 浮层开着时空格/Esc 要能退出去（手机上只有一个浮层盖着，没别的出口）
  useEffect(() => {
    if (narrowOpen === null) return undefined;
    const onKey = (e: KeyboardEvent) => { if (e.key === 'Escape') setNarrowOpen(null); };
    window.addEventListener('keydown', onKey);
    return () => window.removeEventListener('keydown', onKey);
  }, [narrowOpen]);
  useEffect(() => {
    try {
      localStorage.setItem('ngu.panel.left', leftOpen ? '1' : '0');
      localStorage.setItem('ngu.panel.right', rightOpen ? '1' : '0');
    } catch { /* 存不了就这次会话算数，别把界面带崩 */ }
    // 每条走廊 = 面板宽 + 面板自己离边 10px + 与正文之间再留 10px。
    // 以前写死 190/40 且左右共用一个变量，见 EMBEDDED_CSS 里的说明。
    const root = document.documentElement.style;
    root.setProperty('--ngu-pad-left', `${(leftOpen ? PANEL_W_OPEN : PANEL_W_RAIL) + 20}px`);
    root.setProperty('--ngu-pad-right', `${(rightOpen ? PANEL_W_OPEN : PANEL_W_RAIL) + 20}px`);
  }, [leftOpen, rightOpen]);
  // 真正渲染用的开合：窄屏只看 narrowOpen（同一时刻最多一个），宽屏看各自持久化的态。
  const leftShown = narrow ? narrowOpen === 'left' : leftOpen;
  const rightShown = narrow ? narrowOpen === 'right' : rightOpen;
  // 同一个按钮在两种宽度下的动作不同：窄屏是"开这个浮层（顺手关另一个）"，
  // 宽屏是"折叠/展开这一栏"（持久化）。
  const toggleLeft = useCallback(() => {
    if (narrow) setNarrowOpen((cur) => (cur === 'left' ? null : 'left'));
    else setLeftOpen((v) => !v);
  }, [narrow]);
  const toggleRight = useCallback(() => {
    if (narrow) setNarrowOpen((cur) => (cur === 'right' ? null : 'right'));
    else setRightOpen((v) => !v);
  }, [narrow]);
  const embedded = typeof location !== 'undefined' && location.pathname.startsWith('/c/');
  useEffect(() => {
    if (embedded) document.documentElement.dataset.embedded = '1';
  }, [embedded]);
  // 这个对话的所有工具调用（按到达顺序）—— 轨迹面板用。
  // 展开着的调用（轨迹 / 子代理各一个）与它们拉到的日志。
  const [openCall, setOpenCall] = useState('');
  const [openAgent, setOpenAgent] = useState('');
  const [logs, setLogs] = useState<Record<string, string>>({});
  const calls = useMemo(() => state.messages.flatMap((m) => m.tools ?? []), [state.messages]);
  // 下面要交给 ChatStream 的那个数组也必须稳定：它每次是**新数组**时 ChatStream 会当成
  // "来了新内容"，贴底就跳到底部。而 App 自己因为子代理轮询（3 秒一次 setState）
  // 会重渲染 —— 于是用户往上翻历史时，每 3 秒被拽回底部一次（只发生在嵌进壳里的页面）。
  const shown = useMemo(() => visible(state.messages), [state.messages]);
  // 子代理（不是工具调用！）：/api/agents 读 delegate/index.json + jobs/<job>.{meta,exit,log}。
  // 以前这里是 calls.filter(/delegate|subagent|spawn/)：26 次 delegate_check 被当成 26 个
  // "子代理"挂在左栏，日志又去 delegate/ 目录找（新版 delegate 跑在 jobs/ 下）→ 永远显示
  // "（没找到这份日志）"。现在一行=一只真的子代理，状态来自 job 的退出码/进程存活。
  const [agents, setAgents] = useState<AgentRow[]>([]);
  const refreshAgents = useCallback(async () => {
    const id = state.session;
    if (!embedded || id === '') {
      setAgents([]);
      return;
    }
    try {
      setAgents(await listAgents(id));
    } catch {
      /* 保留上一次的列表；断网/旧后端不该把面板清空 */
    }
  }, [embedded, state.session]);
  useEffect(() => {
    void refreshAgents();
    if (!embedded) return undefined;
    const timer = window.setInterval(() => { void refreshAgents(); }, 3000);
    return () => window.clearInterval(timer);
  }, [embedded, refreshAgents]);
  useEffect(() => {
    void refreshAgents();
  }, [refreshAgents, state.messages.length]);
  const listRef = useRef<Session[]>([]);

  listRef.current = list;
  // 只有我们自己发过消息时才认领 session.start：子代理也在同一路事件流上跑
  const waiting = useRef(false);
  // 当前会话的"窗口"：服务端默认只回最近 40 条，更早的按需再要。
  const [window_, setWindow] = useState<{ total: number; loaded: number }>({ total: 0, loaded: 0 });
  // 设置页：一个开关就够，不需要路由。
  const [settingsOpen, setSettingsOpen] = useState(false);
  // 右栏只在真的有包往里放东西时才出现：一个空的 300px 列会一直挤着正文。
  const [panelFilled, setPanelFilled] = useState<boolean>(() => hasSlot('panel'));
  useEffect(() => onSlot((name) => {
    if (name === 'panel') setPanelFilled(hasSlot('panel'));
  }), []);
  // 事件回调建在 `open` 之前（它要 stare 一份稳定的），所以通过 ref 拿到最新的那个。
  const openRef = useRef<(id: string, tail?: number) => void>(() => undefined);

  // 列表拉失败就保留上一次的内容：清空会假报「你没有历史」
  const refresh = useCallback(async () => {
    try { setList(await listSessions()); } catch { /* 保持上一次的列表 */ }
  }, []);

  useEffect(() => {
    applyTheme();
    void refresh().then(() => {
      // 刷新后回到上次那个会话。
      //
      // 不这么做的话：磁盘上 261 个会话一个不少，但界面永远停在"开始一段对话"，
      // 看起来就是"一刷新对话就丢了"。地址栏优先，其次是 localStorage。
      const fromHash = location.hash.startsWith('#s=') ? decodeURIComponent(location.hash.slice(3)) : '';
      // 直链 `/c/<id>/`：壳里每个对话是 iframe，地址带 #s=；但直接打开/收藏这个地址时
      // 没有 hash —— 以前只认 hash，于是 `/c/<id>/` 被当成"新对话"打开（点收藏进来
      // 看到的是一张空白页）。pathname 里那个 id 是权威的（它决定请求打到哪个工作进程）。
      const fromPath = /^\/c\/([^/]+)/.exec(location.pathname)?.[1] ?? '';
      let remembered = '';
      try {
        remembered = localStorage.getItem('ngu.session') ?? '';
      } catch { /* 隐私模式 */ }
      const want = fromPath || fromHash || remembered;
      if (want !== '' && !active.current) openRef.current(want);
    });
    // 包带的界面（主题 / 插槽脚本 / 右栏面板）。失败不影响壳自己跑。
    void loadPackUi();
  }, [refresh]);

  // 事件流的句柄：会话切换时要告诉它"现在看的是哪个对话" ——
  // 后端据此决定这个对话的请求要不要转给它自己的进程。前端仍然只知道会话 id。
  const link_ = useRef<{ stop: () => void; setSession: (id: string) => void } | null>(null)

  useEffect(
    () => {
      if (!linkOn) {
        // 被壳隐藏了：停长连接（切回来时会重连）。
        link_.current?.stop();
        link_.current = null;
        return undefined;
      }
      link_.current = connect({
        onState: (state) => { if (!hiddenRef.current) setLink(state) },
        // 重连成功补拉一次清单（断线期间漏掉的会话变化靠它补上）。
        onOpen: () => { void refresh() },
        onEvent: (ev) => {
          if (active.current === '') {
            if (ev.ev !== 'session.start' || !waiting.current) return;
            // 只认领"清单里还没有"的会话。
            //
            // 以前无条件认领：上一个对话还在跑时，它的 session.start 先到就会被
            // 当成新建的那个对话 —— 于是刚点"新建对话"什么都没做，里面就出现了
            // 别人的思考和工具记录。
            if (listRef.current.some((one) => one.id === ev.session)) return;
            active.current = ev.session;
            dispatch({ t: 'session', session: ev.session });
            // 新对话一开就刷侧栏：后端在 session.start 时会重推清单，这里立刻取一次，
            // 否则"刚开的对话"要等回合结束才出现在列表里。
            void refresh();
          } else if (typeof ev.session === 'string' && ev.session !== active.current) {
            // 只滤"别的会话"的事件。**没有 ev.session 的全局事件要放行**：
            // `sessions.changed` 这种整份清单变更的事件就是这种 —— 以前它带着
            // undefined 来比 `!== active.current` 必然成立，被静默丢掉（壳层认它、
            // 界面一层零命中）。放行之后 `reduce` 的 default 分支会兜住它（不改状态）。
            return;
          }
          // 回合一开始就刷一次侧栏 —— 绿点（running）是这个清单里的字段，
          // 而以前只有 turn.end / session.end 才刷新，于是"在跑的时候不亮灯、
          // 做完了才亮"（用户报的正是这个）。
          if (ev.ev === 'session.start') void refresh();
          dispatch({ t: 'ev', ev });
          if (ev.ev === 'turn.end' || ev.ev === 'session.end') {
            waiting.current = false;
            void refresh();
          }
        },
        // 服务端说"你漏了事件"：漏掉的那几条不可恢复，直接重拉会话状态。
        // 硬接下去只会让界面停在过去的某一帧，而且没有任何地方会报错。
        onResync: () => {
          void refresh();
          if (active.current !== '') openRef.current(active.current);
        },
      });
      return () => { link_.current?.stop(); link_.current = null };
    },
    [linkOn, linkKey, refresh],
  );

  // 展开一个子代理：读它日志尾段的可读版（/api/agents/log：只读 1MB、跳过 thinking、
  // 把事件流渲染成正文+工具行）。跑着的时候每 3 秒刷新一次；收起/换一只就停。
  useEffect(() => {
    if (openAgent === '') return undefined;
    let alive = true;
    const load = () => {
      void agentLog(openAgent)
        .then((text) => { if (alive) setLogs((old) => ({ ...old, [openAgent]: text })); })
        .catch((e: unknown) => {
          if (alive) setLogs((old) => ({ ...old, [openAgent]: '读不到：' + (e instanceof Error ? e.message : String(e)) }));
        });
    };
    load();
    const timer = window.setInterval(load, 3000);
    return () => { alive = false; window.clearInterval(timer); };
  }, [openAgent]);

  // 壳 ↔ 小前端：hide = 标签被隐藏（停 SSE、停轮询）；show = 又切回来了
  // （重连 SSE + 从磁盘重读一遍，拿最新的正文 —— 正在流式的部分也会在文件里）。
  useEffect(() => {
    if (!embedded) return undefined;
    const onMessage = (event: MessageEvent) => {
      const data = event.data as { ngu?: string } | null;
      if (data === null || typeof data !== 'object' || typeof data.ngu !== 'string') return;
      if (data.ngu === 'hide') {
        hiddenRef.current = true;
        setLinkOn(false);
      } else if (data.ngu === 'show') {
        hiddenRef.current = false;
        setLinkOn(true);
        if (active.current !== '') openRef.current(active.current);
      }
    };
    window.addEventListener('message', onMessage);
    return () => window.removeEventListener('message', onMessage);
  }, [embedded]);

  // 不再定时轮询清单：状态变化由事件推（session.start / turn.end / session.end…），
  // SSE 回调收到就 refresh；重连成功（onOpen）与 resync 时也补一次 —— 那是兜底。

  const fail = useCallback((e: unknown) => {
    waiting.current = false;
    dispatch({ t: 'fail', message: reasonOf(e) });
  }, []);

  const send = useCallback((text: string) => {
    waiting.current = true;
    dispatch({ t: 'say', id: uid(), text });
    prompt(text, active.current || undefined)
      .then((ack) => {
        if (!ack.session) return;
        active.current = ack.session;
        dispatch({ t: 'session', session: ack.session });
        // 嵌在壳里：发消息才会起工作进程（打开页面不再起）。刚发出去的这条 SSE 若连的
        // 是入口（没有进程时），拿不到这个对话的事件 —— 重连一次，连到它的进程上。
        if (embedded) setLinkKey((n) => n + 1);
      })
      .catch(fail);
  }, [fail, embedded]);

  const stop = useCallback(() => {
    if (active.current === '') return;
    cancel(active.current).then(() => dispatch({ t: 'idle' })).catch(fail);
  }, [fail]);

  const open = useCallback((id: string, tail?: number) => {
    // 只跟自己的来源说话。一个对话是不是独立进程、在哪个端口上，是后端的事 ——
    // 界面不知道、也不需要知道（之前这里会 location.href 跳到别的端口，那是错的）。
    openSession(id, tail)
      .then((read) => {
        active.current = id;
        const listed = listRef.current.find((one) => one.id === id);
        // 一律用文件读回来的（`session.read` 现在会把 sessions/<id>/partial.json
        // 里那条"正在流式"的消息合并进来）—— 单一真相，切走再切回来、刷新、
        // 换一台设备读到的都一样，不靠界面内存。
        dispatch({
          t: 'load',
          session: id,
          messages: hydrate(read),
          running: listed?.running === true,
        });
        setWindow({ total: read.total ?? read.messages.length, loaded: read.messages.length });
        // 刷新后要能回到这个会话：存 id，也写进地址栏（方便收藏/分享）。
        try {
          localStorage.setItem('ngu.session', id);
        } catch { /* 隐私模式：不影响本次使用 */ }
        const want = '#s=' + id;
        if (location.hash !== want) history.replaceState(null, '', want);
      })
      .catch((e: unknown) => {
        // "没有这个会话" 有两种情况，都要当成新对话，而不是报错：
        //   1. 壳点了「新对话」—— id 是刚生成的，文件要等第一条消息才建
        //   2. iframe 就是为这个 id 开的，用户还没说话
        // 以前这里直接显示成红色错误条（用户看到的 404 就是它）。
        const text = e instanceof Error ? e.message : String(e);
        if (text.includes('没有这个会话')) {
          active.current = id;
          dispatch({ t: 'load', session: id, messages: [], running: false });
          setWindow({ total: 0, loaded: 0 });
          try {
            localStorage.setItem('ngu.session', id);
          } catch { /* 隐私模式 */ }
          const want = '#s=' + id;
          if (location.hash !== want) history.replaceState(null, '', want);
          return;
        }
        fail(e);
      });
  }, [fail]);

  const fresh = useCallback(() => {
    active.current = '';
    waiting.current = false;
    setWindow({ total: 0, loaded: 0 });
    dispatch({ t: 'reset' });
    try {
      localStorage.removeItem('ngu.session');
    } catch { /* 同上 */ }
    if (location.hash !== '') history.replaceState(null, '', location.pathname);
  }, []);

  // 当前会话一变就告诉事件流：后端据此决定"这个对话的请求要不要转给它自己的进程"。
  // 前端只知道会话 id，不知道端口、也不知道后面有几个进程。
  useEffect(() => {
    link_.current?.setSession(state.session ?? '');
  }, [state.session]);

  // 每次渲染把它指到最新的 `open`：事件流那边只认这个引用。
  openRef.current = open;

  // 消息数组的引用单独留着：`cut` 需要最新的消息，但不该因为"消息变了"就换一个
  // 新函数 —— 流式期间消息每个 delta 都变，回调跟着变就等于把 ChatStream / ChatMessage
  // 上的 memo 全废掉（每条消息都跟着重渲染）。
  const messagesRef = useRef(state.messages);
  messagesRef.current = state.messages;

  // 从这里重写 = 删掉这条及其之后 + **把用户那句话重新发一遍**。
  //
  // 之前只做了前半截：界面把消息截短了，但没有向后端重新发请求 —— 于是"重写"
  // 看起来只是把对话删了一截，模型根本没重新答。用户点的是"重写"，不是"删除"。
  const cut = useCallback((id: string) => {
    const list = messagesRef.current;
    const at = list.findIndex((one) => one.id === id);
    if (at < 0) return;
    // 落在助手消息上时，要连同它上面那条用户消息一起重发：用户想改的是自己的提问。
    let anchor = at;
    while (anchor > 0 && list[anchor].role !== 'user') anchor -= 1;
    const text = list[anchor].role === 'user' ? list[anchor].text : '';
    // 先切到那条用户消息之前（用户消息本身也去掉，因为马上要重新发）
    dispatch({ t: 'cut', id: list[anchor].id });
    if (text.trim() !== '') {
      waiting.current = true;
      dispatch({ t: 'say', id: uid(), text });
      prompt(text, active.current || undefined)
        .then((ack) => {
          if (!ack.session) return;
          active.current = ack.session;
          dispatch({ t: 'session', session: ack.session });
        })
        .catch(fail);
    }
  }, [fail]);

  // 从这里分支 = 新建一条独立对话（新 session id + 新 sessions/<新id>.jsonl；旧对话一个字节不改；
  // 不继承旧会话的 sessions/<旧id>/settings.json（packs/模型覆盖等））。只把此条消息为止的历史
  // 复制进新文件（内核 /api/fork 处理）；完成后把壳/窗口整页切到新会话（壳启动时认 #s=<id>）。
  const fork = useCallback((id: string) => {
    const from = active.current;
    if (from === '') return;
    forkSession(from, id)
      .then((ack) => {
        const target = `/#s=${encodeURIComponent(ack.session)}`;
        const top = window.top ?? window;
        top.location.href = target;
      })
      .catch(fail);
  }, [fail]);

  // 要更早的：每次都按"已加载 + 40"整段重取，而不是拼接 —— 拼接要先对齐
  // 两条数据的边界，而边界在压缩之后本来就不直观。
  const loadOlder = useCallback(() => {
    const id = active.current;
    if (id === '') return;
    openRef.current(id, Math.min(window_.loaded + 40, window_.total || window_.loaded + 40));
  }, [window_]);

  // 当前对话自己点名的包（没有就是 undefined → 按全局，不做过滤）。
  // 插槽靠它决定"哪些包的 UI 该在这个对话出现" —— 包不用知道会话 id。
  const activePacks = state.session
    ? list.find((one) => one.id === state.session)?.packs
    : undefined;
  const title = state.session
    ? list.find((one) => one.id === state.session)?.title || state.session
    : '新对话';
  // 说清楚"现在还能不能发"：以前只有"连接断了"半句，用户不知道该等还是该动手。
  const hint =
    link === 'retrying' ? '连不上后端，正在自动重连 —— 这期间发出去的话可能收不到回应'
      : link === 'closed' ? '连接已关闭，刷新页面才能继续对话' : '';

  return (
    <Layout
      title={title}
      sidebar={
        <>
          <Slot name="sidebar.header" ctx={{ session: state.session ?? undefined, packs: activePacks }} />
          <Sidebar
            sessions={list}
            active={state.session || null}
            onOpen={open}
            onNew={fresh}
          />
          <Slot name="sidebar.footer" ctx={{ session: state.session ?? undefined, packs: activePacks }} />
          <Build />
        </>
      }
      details={panelFilled ? <Slot name="panel" ctx={{ session: state.session ?? undefined, packs: activePacks }} style={{ height: '100%' }} /> : undefined}
      actions={
        <button type="button" style={S.action} title="设置（模型、密钥、压缩、主题）" onClick={() => setSettingsOpen(true)}>
          <span aria-hidden="true">⚙</span> 设置
        </button>
      }
      overlay={<Settings open={settingsOpen} onClose={() => setSettingsOpen(false)} session={state.session || ''} />}
      main={
        <>
        {embedded && (
          <>
            <style>{EMBEDDED_CSS}</style>
            {/* 左：子代理 */}
            <aside className="nv-panel" data-open={leftShown ? '1' : '0'} style={panelBox('left', leftShown)} aria-label="子代理">
              {leftShown ? (
                <>
                  <div style={PANEL.head}>
                    <span>
                      子代理{agents.length > 0
                        ? ` · ${agents.length}${agents.some((a) => a.status === 'running') ? `（${agents.filter((a) => a.status === 'running').length} 在跑）` : ''}`
                        : ''}
                    </span>
                    <button
                      type="button"
                      style={PANEL.fold}
                      onClick={() => (narrow ? setNarrowOpen(null) : setLeftOpen(false))}
                      title="收起子代理面板"
                      aria-label="收起子代理面板"
                      aria-expanded
                    >⟨</button>
                  </div>
                  <div style={PANEL.body}>
                    {agents.length === 0 ? (
                      <div style={PANEL.empty}>还没有子代理。模型调用 delegate 后会出现在这里。</div>
                    ) : (
                      agents.map((a) => {
                        const key = a.job || a.id;
                        const running = a.status === 'running';
                        const stale = a.status === 'stale';
                        const failed = a.status === 'done' && a.exit !== null && a.exit !== 0;
                        const tint = running
                          ? 'var(--accent,#2f6feb)'
                          : failed ? 'var(--danger,#c62f2f)'
                            : stale ? 'var(--muted,#5f6672)' : 'var(--ok,#188049)';
                        // 面板里只放最短的状态（"已停（没留退出码）"这种解释挪到 title /
                        // 展开后的详情里）：一行总共 170px，中文长短语会把名字那一格挤成 0，
                        // 于是状态自己折成竖排（视觉 QA 缺陷 6 的原样）。
                        const state = running ? '在跑' : stale ? '已停' : `退出 ${a.exit ?? '?'}`;
                        const stateLong = running ? '子代理正在跑'
                          : stale ? '已停（没留下退出码）'
                            : `退出码 ${a.exit ?? '未知'}${failed ? '，失败' : ''}`;
                        const open = openAgent === key;
                        return (
                          <div key={key + '-' + a.n}>
                            {/* aria-expanded 让读屏知道这行能展开；否则只剩一个"名字+状态"的按钮 */}
                            <button
                              type="button"
                              style={PANEL.rowBtn}
                              onClick={() => setOpenAgent((cur) => (cur === key ? '' : key))}
                              title={`${a.name || a.id} · ${stateLong}${a.task ? `
${a.task}` : ''}`}
                              aria-expanded={open}
                            >
                              <span style={{ color: tint }} aria-hidden="true">{running ? '●' : failed ? '✗' : stale ? '○' : '✓'}</span>
                              <span style={PANEL.name}>{a.name || a.id}</span>
                              <span style={PANEL.meta}>{state} {open ? '▾' : '▸'}</span>
                            </button>
                            {open && (
                              <div style={PANEL.detail}>
                                <div style={PANEL.kv}>任务：{a.task || '（没记）'}</div>
                                <div style={PANEL.kv}>
                                  id：{a.id} · job：{a.job || '?'} · 模型：{a.model || '跟全局'} · 日志 {Math.max(1, Math.round(a.log_bytes / 1024))}KB
                                </div>
                                <pre style={PANEL.pre}>{logs[key] ?? '（读取中…）'}</pre>
                              </div>
                            )}
                          </div>
                        );
                      })
                    )}
                  </div>
                </>
              ) : (
                <button
                  type="button"
                  style={PANEL.rail}
                  onClick={() => (narrow ? toggleLeft() : setLeftOpen(true))}
                  title="展开子代理"
                  aria-label={`展开子代理面板${agents.length > 0 ? `（${agents.length} 只）` : ''}`}
                  aria-expanded={false}
                >
                  <span style={PANEL.railText}>子代理</span>
                  {agents.length > 0 && <span style={PANEL.railBadge}>{agents.length}</span>}
                </button>
              )}
            </aside>
            {/* 右：轨迹 */}
            <aside className="nv-panel" data-open={rightShown ? '1' : '0'} style={panelBox('right', rightShown)} aria-label="工具调用轨迹">
              {rightShown ? (
                <>
                  <div style={PANEL.head}>
                    <span>轨迹 · {calls.length} 次调用</span>
                    <button
                      type="button"
                      style={PANEL.fold}
                      onClick={() => (narrow ? setNarrowOpen(null) : setRightOpen(false))}
                      title="收起轨迹面板"
                      aria-label="收起轨迹面板"
                      aria-expanded
                    >⟩</button>
                  </div>
                  <div style={PANEL.body}>
                    {calls.length === 0 && (
                      <div style={PANEL.empty}>这段对话还没有工具调用。</div>
                    )}
                    {calls.map((c) => {
                      const open = openCall === c.id;
                      return (
                        <div key={c.id}>
                          <button
                            type="button"
                            style={PANEL.rowBtn}
                            onClick={() => setOpenCall((cur) => (cur === c.id ? '' : c.id))}
                            title={String(c.args?.command ?? c.args?.path ?? c.name)}
                            aria-expanded={open}
                          >
                            <span aria-hidden="true">{c.ok === false ? '✗' : c.ok === undefined ? '●' : '✓'}</span>
                            <span style={PANEL.name}>{c.name}</span>
                            <span style={PANEL.meta}>{c.ms !== undefined ? `${c.ms}ms` : ''} {open ? '▾' : '▸'}</span>
                          </button>
                          {open && (
                            <div style={PANEL.detail}>
                              <div style={PANEL.kv}>参数</div>
                              <pre style={PANEL.pre}>{JSON.stringify(c.args ?? {}, null, 1).slice(0, 2000)}</pre>
                              {c.body !== undefined && (
                                <>
                                  <div style={PANEL.kv}>结果</div>
                                  <pre style={PANEL.pre}>{String(c.body).slice(0, 3000)}</pre>
                                </>
                              )}
                            </div>
                          )}
                        </div>
                      );
                    })}
                  </div>
                </>
              ) : (
                <button
                  type="button"
                  style={PANEL.rail}
                  onClick={() => (narrow ? toggleRight() : setRightOpen(true))}
                  title="展开轨迹"
                  aria-label={`展开轨迹面板${calls.length > 0 ? `（${calls.length} 次调用）` : ''}`}
                  aria-expanded={false}
                >
                  <span style={PANEL.railText}>轨迹</span>
                  {calls.length > 0 && <span style={PANEL.railBadge}>{calls.length}</span>}
                </button>
              )}
            </aside>
          </>
        )}

          <Slot name="main.above" ctx={{ session: state.session ?? undefined, packs: activePacks }} />
          {hint !== '' && <div role="status" style={S.banner}>{hint}</div>}
          <ChatStream
            session={state.session}
            packs={activePacks}
            messages={shown}
            running={state.running}
            onBranch={cut}
            onFork={fork}
            total={window_.total}
            loaded={window_.loaded}
            onLoadOlder={loadOlder}
          />
          {state.error !== undefined && (
            <div style={S.errorWrap}>
              <div role="alert" style={S.error}>{state.error}</div>
            </div>
          )}
          <div style={S.composer}>
            <Slot name="composer.above" ctx={{ session: state.session ?? undefined, packs: activePacks }} />
            <Composer
              onSend={send}
              onCancel={stop}
              running={state.running}
            />
            <Slot name="composer.below" ctx={{ session: state.session ?? undefined, packs: activePacks }} />
          </div>
        </>
      }
    />
  );
}

export default App;