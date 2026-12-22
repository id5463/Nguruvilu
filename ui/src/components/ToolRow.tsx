import { memo, useEffect, useRef, useState, type CSSProperties } from 'react';
import type { ToolCall } from '../types';

export type ToolRowProps = {
  call: ToolCall;
};

const MONO = 'ui-monospace, SFMono-Regular, Menlo, Consolas, "Liberation Mono", monospace';
const MAX_PREVIEW = 64;
const MAX_BODY = 6000;

// keyframes 没法写成行内样式，只能挂一张样式表。模块加载时插一次，
// 不用每行都渲染一个 <style>（一个回合几十个工具行，那样会重复几十份）。
const SPIN_CSS = `
@keyframes ngu-tool-spin { from { transform: rotate(0deg) } to { transform: rotate(360deg) } }
.ngu-tool-spin { display: inline-block; width: 10px; height: 10px; box-sizing: border-box;
  border: 2px solid var(--border, #3a3a3a); border-top-color: var(--accent, #4c8dff);
  border-radius: 50%; animation: ngu-tool-spin .7s linear infinite }
@media (prefers-reduced-motion: reduce) { .ngu-tool-spin { animation-duration: 2.4s } }
`;

if (typeof document !== 'undefined' && !document.getElementById('ngu-tool-spin-css')) {
  const sheet = document.createElement('style');
  sheet.id = 'ngu-tool-spin-css';
  sheet.textContent = SPIN_CSS;
  document.head.appendChild(sheet);
}

type Status = 'running' | 'ok' | 'error';

const S: Record<string, CSSProperties> = {
  row: { margin: '10px 0', border: '1px solid var(--border, #e4e4e7)', borderRadius: 10, overflow: 'hidden', background: 'var(--panel, #f7f8fa)', maxWidth: '100%' },
  head: { display: 'flex', alignItems: 'center', gap: 8, width: '100%', boxSizing: 'border-box', padding: '7px 11px', border: 0, background: 'transparent', color: 'var(--fg, #18181b)', font: 'inherit', fontSize: 12.5, lineHeight: 1.5, textAlign: 'left', cursor: 'pointer' },
  glyph: { flex: 'none', display: 'inline-flex', alignItems: 'center', justifyContent: 'center', width: 13, fontSize: 13, fontWeight: 700, lineHeight: 1 },
  name: { flex: 'none', fontFamily: MONO, fontSize: 12.5, fontWeight: 600 },
  ms: { flex: 'none', color: 'var(--muted, #71717a)', fontSize: 12, fontVariantNumeric: 'tabular-nums' },
  note: { flex: 'none', fontSize: 12, fontWeight: 600 },
  arg: { flex: '1 1 auto', minWidth: 0, overflow: 'hidden', whiteSpace: 'nowrap', textOverflow: 'ellipsis', color: 'var(--muted, #71717a)', fontFamily: MONO, fontSize: 12 },
  // 被裁时的那一句提示。不抢参数的颜色（muted，但比参数再小半号），也不允许被压掉
  // （flex: none）—— 它存在的全部意义是"在被裁的时候还在"。
  more: { flex: 'none', color: 'var(--muted, #71717a)', fontSize: 11, whiteSpace: 'nowrap', opacity: 0.9 },
  chev: { flex: 'none', marginLeft: 'auto', paddingLeft: 4, color: 'var(--muted, #71717a)', fontSize: 10, transition: 'transform .12s ease' },
  panel: { padding: '2px 11px 11px', borderTop: '1px dashed var(--border, #e4e4e7)' },
  // 大写微标签：一眼区分"输入"和"输出"，比中文标签占的横向空间小
  label: { margin: '10px 0 5px', color: 'var(--muted, #71717a)', fontSize: 10, fontWeight: 700, letterSpacing: '.09em', textTransform: 'uppercase' },
  pre: { margin: 0, padding: '9px 11px', maxHeight: 320, overflow: 'auto', borderRadius: 8, border: '1px solid var(--border, #e4e4e7)', background: 'var(--bg, #fff)', color: 'var(--fg, #18181b)', fontFamily: MONO, fontSize: 12, lineHeight: 1.6, whiteSpace: 'pre-wrap', wordBreak: 'break-word', tabSize: 4 },
  empty: { color: 'var(--muted, #71717a)', fontSize: 12.5, fontStyle: 'italic' },
};

const TONE: Record<Status, CSSProperties> = {
  running: { color: 'var(--muted, #71717a)' },
  ok: { color: 'var(--ok, #16a34a)' },
  error: { color: 'var(--danger, #dc2626)' },
};

const GLYPH: Record<Status, string> = { running: '', ok: '✓', error: '✗' };
const WORD: Record<Status, string> = { running: '运行中', ok: '成功', error: '报错' };

// ok 缺席就是还没收到 tool.end —— 用 undefined 判定运行中，不能用 body 空不空
// （跑成功但没输出的工具 body 就是空字符串）。
const statusOf = (ok?: boolean | null): Status => (ok === undefined || ok === null ? 'running' : ok ? 'ok' : 'error');

const oneLine = (s: string): string => s.replace(/\s+/g, ' ').trim();

// 参数可能是对象、已经是 JSON 字符串、或者循环引用（打字机式的分片拼接会造出这种），
// 所以序列化要兜住异常，不能让它把整个消息流带崩。
const serialize = (args: unknown, pretty: boolean): string => {
  if (typeof args === 'string') return pretty ? args : oneLine(args);
  try {
    const text = JSON.stringify(args, null, pretty ? 2 : undefined) ?? String(args);
    return pretty ? text : oneLine(text);
  } catch {
    return String(args);
  }
};

const previewOf = (args: unknown): string => {
  if (args === undefined || args === null) return '';
  const text = serialize(args, false);
  return text.length > MAX_PREVIEW ? `${text.slice(0, MAX_PREVIEW - 1)}…` : text;
};

/**
 * 这一行的参数在**这一行上**是不是没显示全。
 *
 * 判据有两个来源，缺一个都会漏：
 *   1. `previewOf` 自己截了（超过 MAX_PREVIEW 就由它补了 `…`）—— 与容器宽度无关。
 *   2. 没超 MAX_PREVIEW 但容器太窄，CSS 的 `textOverflow: ellipsis` 把它裁了。
 *      这一条只有渲染后才知道（`scrollWidth > clientWidth`），所以是 ref + 副作用，
 *      并挂一个 ResizeObserver 跟窗口宽度变化。
 *
 * 为什么要报：以前窄屏上参数被裁在字符中间，视觉上像"参数就是这么短"，
 * 用户根本不知道展开这一行能看到完整的（真机 390 截图就是这么误读的）。
 * 所以截断时在同一行末尾明确写一句"展开看全部"，而不是只靠一个可能被切掉的省略号。
 */
const argsPretty = (args: unknown): string => {
  const empty = typeof args === 'object' && args !== null && !Array.isArray(args) && Object.keys(args).length === 0;
  return args === undefined || args === null || empty ? '（无参数）' : serialize(args, true);
};

// 超长输出掐头留尾：报错信息几乎总在最后几行，只留开头等于把有用的删了。
const clip = (s: string): { text: string; cut: number } => {
  if (s.length <= MAX_BODY) return { text: s, cut: 0 };
  const head = Math.floor(MAX_BODY * 0.4);
  const tail = MAX_BODY - head;
  return { text: `${s.slice(0, head)}\n…\n${s.slice(-tail)}`, cut: s.length - MAX_BODY };
};

// memo：流式输出时父组件每个 delta 重渲染，而一个回合里可能有几十个工具行。
// `call` 是 events.ts 里按 id 换新对象的，所以只有真正变了的那一行才会重渲染 ——
// 已完成的工具行不会跟着正文一起重算（也要留着自己的展开状态）。
const ToolRow = memo(function ToolRow({ call }: ToolRowProps) {
  const [open, setOpen] = useState(false);
  const status = statusOf(call.ok);
  const preview = previewOf(call.args);
  const body = typeof call.body === 'string' ? call.body : '';
  const clipped = clip(body);
  const ms = typeof call.ms === 'number' ? call.ms : null;

  // 参数预览是不是被容器裁了（见预览处的注释）。折起来的时候量一次，展开后不用量。
  const argRef = useRef<HTMLSpanElement | null>(null);
  const [argCut, setArgCut] = useState(false);
  useEffect(() => {
    const el = argRef.current;
    if (el === null) return undefined;
    const measure = () => setArgCut(el.scrollWidth > el.clientWidth + 1);
    measure();
    // 拖动窗口宽度（或者别的面板挤过来）都要重量：裁不裁是布局出来的，不是算出来的。
    const observer = typeof ResizeObserver === 'function' ? new ResizeObserver(measure) : null;
    observer?.observe(el);
    return () => observer?.disconnect();
  }, [preview, open]);
  const hidden = argCut || preview.endsWith('…');

  return (
    <div style={S.row}>
      <button
        type="button"
        style={S.head}
        onClick={() => setOpen((v) => !v)}
        aria-expanded={open}
        aria-label={`${call.name}，${WORD[status]}${ms !== null ? `，${ms} 毫秒` : ''}，${open ? '收起' : '展开'}详情`}
      >
        <span style={{ ...S.glyph, ...TONE[status] }} aria-hidden="true">
          {status === 'running' ? <span className="ngu-tool-spin" /> : GLYPH[status]}
        </span>
        <span style={S.name}>{call.name}</span>
        {status === 'ok' && ms !== null && <span style={S.ms}>{ms}ms</span>}
        {status === 'error' && <span style={{ ...S.note, ...TONE.error }}>报错</span>}
        <span ref={argRef} style={S.arg}>{preview}</span>
        {/* 截断了就明说"还有内容，点这行看" —— 说的和做的在同一行上，不用去猜。
            只在折叠时出现：展开后参数就在下面，这话就多余了。 */}
        {hidden && !open ? <span style={S.more} aria-hidden="true">·展开看全部</span> : null}
        <span style={{ ...S.chev, transform: open ? 'rotate(90deg)' : 'none' }} aria-hidden="true">
          ▶
        </span>
      </button>
      {open && (
        <div style={S.panel}>
          <div style={S.label}>参数</div>
          <pre style={S.pre}>{argsPretty(call.args)}</pre>
          <div style={S.label}>
            {status === 'running' ? '输出（运行中）' : '输出'}
            {clipped.cut > 0 && `（太长，省略 ${clipped.cut} 字）`}
          </div>
          {body ? (
            <pre style={S.pre}>{clipped.text}</pre>
          ) : (
            <div style={S.empty}>{status === 'running' ? '等待结果…' : '（无输出）'}</div>
          )}
        </div>
      )}
    </div>
  );
});

export default ToolRow;
