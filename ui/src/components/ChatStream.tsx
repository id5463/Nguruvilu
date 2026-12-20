import { useCallback, useEffect, useLayoutEffect, useRef, useState } from 'react';
import type { CSSProperties } from 'react';
import type { ChatMessage as Message } from '../types';
import ChatMessage from './ChatMessage';
import { Slot } from './Slot';

export type ChatStreamProps = {
  messages: Message[];
  running: boolean;
  /** 当前会话 id：消息级插槽要把它交给包（包可以用 scope 只给某个对话挂东西）。 */
  session?: string | null;
  /** 当前会话启用了哪些包（消息级插槽也按它过滤）。 */
  packs?: string[];
  onBranch?: (messageId: string) => void;
  /** 从这里分支：新建独立会话（到这条消息为止）；缺省不显示按钮。 */
  onFork?: (messageId: string) => void;
  /** 这个会话一共多少条、已加载多少条。两者不等就在顶部提示"还能往上看"。 */
  total?: number;
  loaded?: number;
  onLoadOlder?: () => void;
};

// 距底不到这么多像素就算"贴着底"。留余量是因为亚像素取整和滚动条抖动会让
// scrollTop 永远差 scrollHeight 一两像素，零容差会让跟随一直失效。
const STICKY_GAP = 48;

const NOOP = () => {};

// 伪类和 keyframes 写不进行内样式，只能挂一张样式表；模块加载时插一次，
// 不放进渲染路径（流式时每秒重渲染几十次，那样会重复插几十份 <style>）。
const CSS = `
.ngu-stream:focus-visible{outline:2px solid var(--accent,#4c8dff);outline-offset:-2px}
.ngu-stream-jump:hover{filter:brightness(1.08)}
.ngu-stream-jump:focus-visible{outline:2px solid var(--accent,#4c8dff);outline-offset:2px}
@keyframes ngu-stream-pulse{50%{opacity:.35}}
.ngu-stream-dot{display:inline-block;width:6px;height:6px;border-radius:50%;
  background:var(--accent,#4c8dff);animation:ngu-stream-pulse 1.2s ease-in-out infinite}
@media (prefers-reduced-motion:reduce){.ngu-stream-dot{animation-duration:3s}}
`;

if (typeof document !== 'undefined' && !document.getElementById('ngu-stream-css')) {
  const sheet = document.createElement('style');
  sheet.id = 'ngu-stream-css';
  sheet.textContent = CSS;
  document.head.appendChild(sheet);
}

const S: Record<string, CSSProperties> = {
  wrap: { position: 'relative', display: 'flex', flexDirection: 'column', flex: 1, minHeight: 0 },
  scroll: { flex: 1, minHeight: 0, overflowY: 'auto', overscrollBehaviorY: 'contain', padding: '16px 0 20px' },
  column: { display: 'flex', flexDirection: 'column', gap: 14, boxSizing: 'border-box', width: '100%', maxWidth: 820, margin: '0 auto', padding: '0 16px' },
  typing: { display: 'flex', alignItems: 'center', gap: 8, color: 'var(--muted, #71717a)', fontSize: 13 },
  empty: { display: 'flex', flexDirection: 'column', alignItems: 'center', justifyContent: 'center', gap: 8, minHeight: 260, textAlign: 'center' },
  emptyTitle: { color: 'var(--fg, #18181b)', fontSize: 15, fontWeight: 600 },
  emptyText: { margin: 0, maxWidth: 460, color: 'var(--muted, #71717a)', fontSize: 13.5, lineHeight: 1.75, textAlign: 'center' },
  emptyMark: {
    fontSize: 22, lineHeight: 1, color: 'var(--accent, #2f6feb)', opacity: 0.75, marginBottom: 2,
  },
  emptyKeys: {
    display: 'flex', flexWrap: 'wrap', justifyContent: 'center', gap: '6px 16px',
    marginTop: 4, fontSize: 12, color: 'var(--muted, #6b7280)',
  },
  kbd: {
    display: 'inline-block', padding: '1px 5px', margin: '0 1px', fontFamily: 'inherit', fontSize: 11,
    border: '1px solid var(--border, #e3e6ea)', borderBottomWidth: 2, borderRadius: 5,
    background: 'var(--code-bg, #f5f6f8)',
  },
  older: {
    alignSelf: 'center', margin: '4px 0 12px', padding: '6px 14px', fontSize: 12,
    border: '1px solid var(--border, #e3e6ea)', borderRadius: 999, background: 'transparent',
    color: 'var(--muted, #6b7280)', cursor: 'pointer',
  },
  jump: { position: 'absolute', left: '50%', bottom: 14, transform: 'translateX(-50%)', display: 'inline-flex', alignItems: 'center', gap: 6, padding: '6px 14px', border: '1px solid var(--border, #e4e4e7)', borderRadius: 999, background: 'var(--bg, #fff)', color: 'var(--fg, #18181b)', boxShadow: '0 4px 14px rgba(0,0,0,.18)', font: 'inherit', fontSize: 12.5, cursor: 'pointer', transition: 'filter .12s ease' },
};

function EmptyNote({ running }: { running: boolean }) {
  // role="note"：空列表上没有消息，读屏不该在这里等新条目
  return (
    <div style={S.empty} role="note">
      <div style={S.emptyMark} aria-hidden="true">◆</div>
      <div style={S.emptyTitle}>{running ? '正在回应…' : '开始一段对话'}</div>
      <p style={S.emptyText}>
        直接说你要做什么就行 —— 读文件、跑命令、改代码都在同一条对话里。
      </p>
      <div style={S.emptyKeys}>
        <span><kbd style={S.kbd}>Enter</kbd> 发送</span>
        <span><kbd style={S.kbd}>Shift</kbd>+<kbd style={S.kbd}>Enter</kbd> 换行</span>
        <span><kbd style={S.kbd}>⚙</kbd> 右上角改模型和密钥</span>
      </div>
    </div>
  );
}

export default function ChatStream({
  messages,
  running,
  session,
  packs,
  onBranch,
  onFork,
  total = 0,
  loaded = 0,
  onLoadOlder,
}: ChatStreamProps) {
  const scrollRef = useRef<HTMLDivElement | null>(null);
  const contentRef = useRef<HTMLDivElement | null>(null);
  // 跟随状态放 ref：滚动事件每帧都来，进 state 会把整棵树重渲染一遍。
  // state 只用来切"回到最新"按钮的显隐，值没变时 React 自己跳过。
  const stickyRef = useRef(true);
  const countRef = useRef(messages.length);
  const firstIdRef = useRef(messages[0]?.id);
  const [stuck, setStuck] = useState(true);

  const toBottom = useCallback(() => {
    const el = scrollRef.current;
    // 不用 scrollTo({behavior:'smooth'})：流式追加时平滑动画永远追不上内容高度
    if (el) el.scrollTop = el.scrollHeight;
  }, []);

  const setSticky = useCallback((on: boolean) => {
    stickyRef.current = on;
    setStuck((prev) => (prev === on ? prev : on));
  }, []);

  const onScroll = useCallback(() => {
    const el = scrollRef.current;
    if (el) setSticky(el.scrollHeight - el.scrollTop - el.clientHeight <= STICKY_GAP);
  }, [setSticky]);

  // messages 每次流式追加都是新数组，这里就是"新内容到达"的唯一入口。
  // 贴底才跟；用户翻上去之后 stickyRef 已经是 false，再长什么都不做。
  useLayoutEffect(() => {
    const prevCount = countRef.current;
    const prevFirst = firstIdRef.current;
    countRef.current = messages.length;
    firstIdRef.current = messages[0]?.id;
    // 整段换掉（切会话、清空重来）时不能沿用上一个会话的阅读位置；
    // 判据是"第一条变了"，比长度变化可靠——换会话后长度也可能恰好相同。
    const switched = prevFirst !== messages[0]?.id;
    if (switched || (prevCount === 0 && messages.length > 0)) stickyRef.current = true;
    if (!stickyRef.current) {
      setStuck(false);
      return;
    }
    setStuck(true);
    toBottom();
  }, [messages, running, toBottom]);

  // 图片解码、代码块撑开、字体置换都会在 messages 不变时改变高度，
  // 只在"贴底"时补一次，免得内容一高就把翻历史的用户拽下去。
  useEffect(() => {
    const content = contentRef.current;
    const el = scrollRef.current;
    if (!content || !el || typeof ResizeObserver === 'undefined') return;
    const ro = new ResizeObserver(() => {
      if (stickyRef.current) toBottom();
    });
    ro.observe(content);
    ro.observe(el);
    return () => ro.disconnect();
  }, [toBottom]);

  const jump = useCallback(() => {
    setSticky(true);
    toBottom();
  }, [setSticky, toBottom]);

  const last = messages[messages.length - 1];
  const empty = messages.length === 0;

  return (
    <div style={S.wrap}>
      <div
        ref={scrollRef}
        className="ngu-stream"
        style={S.scroll}
        onScroll={onScroll}
        // 可聚焦才滚得动：键盘用户（PageUp、空格、方向键）需要容器自己收这些键
        tabIndex={0}
        role="log"
        aria-label="对话消息"
        aria-busy={running || undefined}
      >
        <div ref={contentRef} style={S.column}>
          {/* 只加载了最近一段：告诉用户上面还有，并给一个明确的动作。 */}
          {total > loaded && onLoadOlder ? (
            <button type="button" style={S.older} onClick={onLoadOlder}>
              更早还有 {total - loaded} 条，点这里加载
            </button>
          ) : null}
          {empty ? (
  <EmptyNote running={running} />
          ) : (
            messages.map((message) => (
              // 一条消息 + 它自己的插槽。包可以在这里加按钮（复制、重写、导出…），
              // 而壳不需要知道它们是什么。
              //
              // `contentVisibility` 是"长会话不卡"的答案，而且比虚拟滚动便宜得多：
              // 屏外消息不再排版和绘制，但 DOM 还在 —— 页面搜索、Ctrl+F、锚点跳转、
              // 以及"往回滚还想看见原文"全都不受影响。真正的虚拟滚动要自己管高度
              // 和滚动位置，换来的只是省一点内存，而代价是所有这些能力都得重做。
              <div
                key={message.id}
                style={{
                  contentVisibility: 'auto',
                  containIntrinsicSize: '120px',
                }}
              >
                <ChatMessage message={message} onBranch={onBranch ?? NOOP} onFork={onFork} />
                <Slot
                  name="message.actions"
                  ctx={{
                    // 会话也带过去：包可以用 scope 只给某个对话挂东西。
                    session: session ?? undefined,
                    packs: packs,
                    message: {
                      id: message.id,
                      role: message.role,
                      text: message.text,
                      name: message.name,
                    },
                  }}
                />
              </div>
            ))
          )}
          {running && last?.role !== 'assistant' && (
            <div style={S.typing} role="status">
              <span className="ngu-stream-dot" aria-hidden="true" />
              正在回应…
            </div>
          )}
        </div>
      </div>
      {!stuck && (
        <button
          type="button"
          className="ngu-stream-jump"
          style={S.jump}
          onClick={jump}
          title="跳到最后一条消息"
        >
          <span aria-hidden="true">↓</span> 回到最新
        </button>
      )}
    </div>
  );
}
