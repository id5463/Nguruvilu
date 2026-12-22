import { memo, useEffect, useRef, useState, type CSSProperties } from 'react';
import type { ChatMessage as Msg, Usage } from '../types';
import Button from './Button';
import { copyText } from '../services/clipboard';
import Markdown from './Markdown';
import ToolRow from './ToolRow';

export type ChatMessageProps = {
  message: Msg;
  /** 参数是这条消息的 id，由上层决定是「编辑后另开分支」还是「重新生成」。 */
  onBranch: (id: string) => void;
  /** 从这里分支：开一条独立的新对话（新文件、旧对话不动、不继承本对话的包/设置）；可选，缺省不显示按钮。 */
  onFork?: (id: string) => void;
};

/**
 * 一段思考：可折叠。
 *
 * 抽出来是因为思考现在也是**片段**（按到达顺序），一条消息里可能有好几段；
 * 全部塞进一个字符串的话，它们会被并成一整块显示在最上面。
 */
function Think({ text }: { text: string }) {
  const [open, setOpen] = useState(false);
  if (text === '') return null;
  // 展开态要有**视觉**差别，不能只有箭头转了一下：折叠时它是灰底一条（像注释条），
  // 展开后变成一块真正的"画出来的东西"——描边收到强调色的淡边、底色换回正文色，
  // 头上的字也从 muted 抬到 fg。这样"我现在看到的是思考的正文"一眼就成立。
  const box = open ? { ...S.think, ...S.thinkOpen } : S.think;
  const head = open ? { ...S.thinkHead, ...S.thinkHeadOpen } : S.thinkHead;
  return (
    <div style={box} data-open={open || undefined}>
      <button
        type="button"
        style={head}
        aria-expanded={open}
        aria-label={`思考内容，${text.length} 字，${open ? '收起' : '展开'}`}
        onClick={() => setOpen((v) => !v)}
      >
        <span style={{ ...S.chev, transform: open ? 'rotate(90deg)' : 'none' }} aria-hidden="true">
          ▶
        </span>
        <span>思考</span>
        <span>{k(text.length)} 字</span>
        <span style={S.hint}>{open ? '收起' : '展开'}</span>
      </button>
      {open ? <div style={{ ...S.thinkBody, whiteSpace: 'normal' }}><Markdown text={text} /></div> : null}
    </div>
  );
}
/**
 * 按 id 从这条消息的工具表里取一条渲染。
 *
 * 片段里只存 id（工具的结果是后到的，靠 id 回到最新状态），所以渲染时才去查 ——
 * 这样 tool.end 更新工具对象时，片段那一格会自动跟着变，不用同步两份数据。
 */
function ToolRowById({ id, tools }: { id: string; tools: ToolCallLike[] }) {
  const call = tools.find((one) => one.id === id);
  if (!call) return null;
  return <ToolRow call={call} />;
}

type ToolCallLike = NonNullable<Msg['tools']>[number];

// 悬停才浮现动作，但纯行内样式写不出 :hover，所以挂一张样式表；
// :focus-within 一并算上，否则键盘 Tab 进来的按钮是不可见的（透明）。
const CSS = `
.ngu-msg .ngu-msg-actions{opacity:0;transition:opacity .12s ease}
.ngu-msg:hover .ngu-msg-actions,.ngu-msg:focus-within .ngu-msg-actions{opacity:1}
@media (hover:none){.ngu-msg .ngu-msg-actions{opacity:1}}
@media (prefers-reduced-motion:reduce){.ngu-msg .ngu-msg-actions{transition:none}}
`;

if (typeof document !== 'undefined' && !document.getElementById('ngu-msg-css')) {
  const sheet = document.createElement('style');
  sheet.id = 'ngu-msg-css';
  sheet.textContent = CSS;
  document.head.appendChild(sheet);
}

const S: Record<string, CSSProperties> = {
  wrap: { position: 'relative', padding: '20px 0 0', minWidth: 0 },
  wrapUser: { position: 'relative', display: 'flex', flexDirection: 'column', alignItems: 'flex-end', padding: '20px 0 0', minWidth: 0 },
  // 用户气泡用强调色的淡底：灰底在浅色主题里和"代码/工具"那类块撞脸，读的时候要停下来分辨
  bubble: { maxWidth: 'min(78%, 620px)', boxSizing: 'border-box', padding: '10px 15px', borderRadius: 14, background: 'var(--active, rgba(47,111,235,.12))', border: '1px solid color-mix(in srgb, var(--accent, #2f6feb) 22%, transparent)', color: 'var(--fg, #18181b)', fontSize: 15, lineHeight: 1.7, whiteSpace: 'pre-wrap', overflowWrap: 'anywhere' },
  body: { fontSize: 15, lineHeight: 1.75, minWidth: 0, color: 'var(--fg, #18181b)' },
  think: { margin: '0 0 10px', border: '1px solid var(--border, #e4e4e7)', borderRadius: 10, background: 'var(--panel, #f7f8fa)' },
  // 展开态（见 Think）：描边走强调色淡边、底色回正文底、标题字抬到 fg —— 三个变化都在
  // 已有的主题变量里，不新造颜色。折叠态保持"一条灰底"，展开态要明显是"被打开的块"。
  thinkOpen: {
    borderColor: 'color-mix(in srgb, var(--accent, #2f6feb) 34%, var(--border, #e4e4e7))',
    background: 'var(--bg, #fff)',
  },
  thinkHead: { display: 'flex', alignItems: 'center', gap: 6, width: '100%', boxSizing: 'border-box', padding: '5px 10px', border: 0, background: 'transparent', color: 'var(--muted, #71717a)', font: 'inherit', fontSize: 12.5, textAlign: 'left', cursor: 'pointer' },
  thinkHeadOpen: { color: 'var(--fg, #18181b)' },
  thinkBody: { padding: '0 12px 10px', maxHeight: 340, overflowY: 'auto', color: 'var(--muted, #71717a)', fontSize: 13, lineHeight: 1.6, whiteSpace: 'pre-wrap', overflowWrap: 'anywhere' },
  chev: { flex: 'none', display: 'inline-block', fontSize: 10, transition: 'transform .12s ease' },
  hint: { marginLeft: 'auto', fontSize: 12 },
  actions: { display: 'flex', alignItems: 'center', gap: 8, marginTop: 6 },
  usage: { marginTop: 8, color: 'var(--muted, #5f6672)', fontSize: 11.5, fontVariantNumeric: 'tabular-nums' },
  // 系统通知：横向一条细分隔线，字比正文小一号、用 muted —— 一眼看出它不是谁说的话
  system: {
    padding: '8px 0', fontSize: 12.5, lineHeight: 1.7, textAlign: 'center',
    color: 'var(--muted, #5f6672)', borderTop: '1px dashed var(--border, #e4e4e7)',
    borderBottom: '1px dashed var(--border, #e4e4e7)', overflowWrap: 'anywhere',
  },
  error: { marginTop: 6, color: 'var(--danger, #dc2626)', fontSize: 13, whiteSpace: 'pre-wrap', overflowWrap: 'anywhere' },
};

// token 动辄上万，界面只需要一个量级；完整数字留在 aria-label 里给读屏。
const k = (n: number): string => (n >= 1000 ? `${(n / 1000).toFixed(1).replace(/\.0$/, '')}k` : String(n));

const usageLine = (u: Usage): string => {
  const parts = [`↑ ${k(u.in)}`, `↓ ${k(u.out)}`];
  if (u.cached > 0) parts.push(`缓存 ${k(u.cached)}`);
  return parts.join(' · ');
};

const usageLabel = (u: Usage): string => {
  const base = `用量：输入 ${u.in}，输出 ${u.out}`;
  return u.cached > 0 ? `${base}，缓存命中 ${u.cached}` : base;
};

export const ChatMessage = memo(function ChatMessage({ message, onBranch, onFork }: ChatMessageProps) {
  // 流式思考时正文还没开始，默认展开更好读；历史消息（已有正文）默认折叠。
  const user = message.role === 'user';
  const thinking = typeof message.thinking === 'string' ? message.thinking : '';
  const tools = message.tools ?? [];

  const [copied, setCopied] = useState('');
  // 记着这把定时器：连续点两次"复制"时上一次的回调还在跑，会把第二次的"已复制"
  // 提前抹掉；组件卸载时也该收掉（长会话里每条消息各留一把不算多，但没必要）。
  const copyTimer = useRef<number | undefined>(undefined);
  useEffect(() => () => window.clearTimeout(copyTimer.current), []);
  const copy = () => {
    void copyText(message.text ?? '').then((ok) => {
      setCopied(ok ? '已复制' : '复制失败');
      window.clearTimeout(copyTimer.current);
      copyTimer.current = window.setTimeout(() => setCopied(''), 1500);
    });
  };

  const branch = (
    <div className="ngu-msg-actions" style={S.actions}>
      <Button kind="ghost" onClick={copy} title="复制这条消息的正文">
        {copied || '复制'}
      </Button>
      <Button kind="ghost" onClick={() => onBranch(message.id)} title="删掉这条及其之后，并把用户那句话重新发一遍">
        从这里重写
      </Button>
      {onFork && /^m-/.test(message.id) ? (
        <Button
          kind="ghost"
          onClick={() => onFork(message.id)}
          title="从这里分支：新开一条独立对话，只保留到此条为止的消息；新文件、旧对话不动、不继承本对话的包/设置"
        >
          分支
        </Button>
      ) : null}
    </div>
  );

  if (user) {
    return (
      <div className="ngu-msg" data-role="user" style={S.wrapUser}>
        <div style={S.bubble}><Markdown text={message.text} /></div>
        {message.error ? (
          <div role="alert" style={S.error}>
            {message.error}
          </div>
        ) : null}
        {branch}
      </div>
    );
  }

  // 系统通知（上下文已压缩 / 剪短了几条 / 这次没压缩…）不是模型说的话：
  // 以前它按助手消息的样子渲染 —— 15px 正文、还会带「复制 / 从这里重写 / 分支」
  // 三个动作。"从这里重写"对一条"上下文已压缩"的通知毫无意义，点了还会把
  // 那段会话截断重发。这里给它自己的一行小字。
  if (message.role === 'system') {
    return (
      <div className="ngu-msg" data-role="system" style={S.system} role="note">
        {message.text}
      </div>
    );
  }

  return (
    <div className="ngu-msg" data-role={message.role} style={S.wrap}>
      {/* 老会话（没有片段）的思考还在这一个字符串里：只有这时才画在顶部。
          新消息的思考是片段，按到达顺序画在中间。 */}
      {thinking !== '' && !(message.parts && message.parts.length > 0) ? (
        <Think text={thinking} />
      ) : null}
      {/* 按**事件到达顺序**渲染片段。
          模型经常"说一句 → 调工具 → 再说一句"，而消息以前只有 text + tools[]
          两个字段：正文被并成一整块、工具统一排到最后，于是界面上永远是
          "对话在前、工具在后"，和真实发生顺序不符。
          老会话没有 parts（历史记录里只有终态），退回 text + tools 的顺序。 */}
      {(message.parts && message.parts.length > 0
        ? message.parts.map((part, index) => (
            part.kind === 'text' ? (
              <div key={`t${index}`} style={S.body}>
                <Markdown text={part.text} />
              </div>
            ) : part.kind === 'thinking' ? (
              <Think key={`k${index}`} text={part.text} />
            ) : (
              <ToolRowById key={`c${index}-${part.id}`} id={part.id} tools={tools} />
            )
          ))
        : (
          <>
            {message.text !== '' ? (
              <div style={S.body}>
                <Markdown text={message.text} />
              </div>
            ) : null}
            {tools.map((call) => (
              <ToolRow key={call.id} call={call} />
            ))}
          </>
        ))}
      {message.usage ? (
        <div style={S.usage} aria-label={usageLabel(message.usage)}>
          {usageLine(message.usage)}
        </div>
      ) : null}
      {message.error ? (
        <div role="alert" style={S.error}>
          {message.error}
        </div>
      ) : null}
      {branch}
    </div>
  );
});

export default ChatMessage;
