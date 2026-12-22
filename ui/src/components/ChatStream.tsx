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
  // scrollbar-gutter：滚动条出现/消失时不给正文列腾挪宽度 —— 短对话一说长，
  // 整列文字会横向抖一下 10px，正读着的人会看丢行。
  // overflowAnchor:'none' 是必须的，实测（真 Chrome）：
  // 浏览器自己的"滚动锚定"也会在**上方**插入内容时补一次 scrollTop。我们按
  // 「内容盒长高多少就补多少」自己补一次 → 两笔叠加，scrollTop 走成两倍
  // （一次加载：真实增长 5360px，scrollTop 却跳了 10720px，用户眼前那行被顶下去半屏）。
  // 关掉浏览器的锚定，由我们的精确补偿独家负责，结果才可预测。
  scroll: { flex: 1, minHeight: 0, overflowY: 'auto', overscrollBehaviorY: 'contain', overflowAnchor: 'none', scrollbarGutter: 'stable', padding: '16px 0 20px' },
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
  const lastIdRef = useRef(messages[messages.length - 1]?.id);
  const sessionRef = useRef(session);
  // 内容盒总高的两份记录，各有各的读者：
  //   heightRef —— 每次 layout 之后写（"往前补消息"拿它当基线算补偿量）
  //   observedRef —— 只有 ResizeObserver 回调写，用来判断"这一轮高度到底变了没"
  // 合成一个变量会出事（实测）：layout 里优先把它写成新高度，紧接着 RO 回调一看
  // "高度和记的一样"就不跟随了 —— 于是首屏加载完停在离底 336px 的地方，
  // 流式输出的最后几千像素也追不上。
  const heightRef = useRef(0);
  const observedRef = useRef(0);
  const frameRef = useRef(0);
  // 我们刚写过几次 scrollTop。scroll 事件是异步补发的（写一次最多来一条），
  // 用它把这些事件和"用户主动滚"区分开 —— 见 onScroll 里的说明。
  const programmaticRef = useRef(0);
  const [stuck, setStuck] = useState(true);

  // 写 scrollTop 的唯一出口：顺手记一笔，好让 onScroll 认得出这是自己干的。
  const writeTop = useCallback((el: HTMLElement, top: number) => {
    programmaticRef.current += 1;
    el.scrollTop = top;
    // 兜底清零：写了一个被夹住的值（内容还没排完）时，浏览器可能一条 scroll
    // 都不补 —— 那就没人来消耗这笔计数，之后用户真滚一下会被误吃掉。
    window.setTimeout(() => { if (programmaticRef.current > 0) programmaticRef.current -= 1; }, 250);
  }, []);

  const toBottom = useCallback(() => {
    const el = scrollRef.current;
    // 不用 scrollTo({behavior:'smooth'})：流式追加时平滑动画永远追不上内容高度
    if (el) writeTop(el, el.scrollHeight);
  }, [writeTop]);

  // 贴底跟随按帧合并。内容每个 delta 都长高，一次性写 scrollTop 会触发同步重排；
  // 一次 delta 里常常连带好几件事（text、usage、工具行），逐次写就等于一帧排好几次。
  const follow = useCallback(() => {
    if (frameRef.current !== 0) return;
    if (typeof requestAnimationFrame !== 'function') {
      toBottom();
      return;
    }
    frameRef.current = requestAnimationFrame(() => {
      frameRef.current = 0;
      // 这一帧之间用户可能已经滚上去了：写 scrollTop 前再确认一次，
      // 否则"上一帧排的跟随"会把刚翻上去的人拽回底部（就是不跟手的那种抖动）。
      if (stickyRef.current) toBottom();
    });
  }, [toBottom]);

  useEffect(() => () => {
    if (frameRef.current !== 0 && typeof cancelAnimationFrame === 'function') {
      cancelAnimationFrame(frameRef.current);
    }
    frameRef.current = 0;
  }, []);

  const setSticky = useCallback((on: boolean) => {
    stickyRef.current = on;
    setStuck((prev) => (prev === on ? prev : on));
  }, []);

  const onScroll = useCallback(() => {
    const el = scrollRef.current;
    if (!el) return;
    // 自己写 scrollTop 引出的 scroll 事件不能被读成"用户滚上去了"。
    //
    // 实测到的坑：内容还在布局（`contentVisibility: auto` 的条目要等下一帧才排完），
    // 这一刻写 scrollHeight 会被**夹住**在旧高度上 —— 紧接着内容长到真高度、浏览器
    // 补发一次 scroll 事件，此时 gap 是几百像素 → 我们把 sticky 判成 false，
    // 之后再增长就再也不跟随了（首屏加载完停在离底 336px，流式输出追不上尾巴）。
    // 判据：这个程序中写入的 scroll 事件一律不参与"用户是否翻上去"的判定。
    if (programmaticRef.current > 0) {
      programmaticRef.current -= 1;
      return;
    }
    setSticky(el.scrollHeight - el.scrollTop - el.clientHeight <= STICKY_GAP);
  }, [setSticky]);

  // messages 每次流式追加都是新数组，这里就是"新内容到达"的唯一入口。
  // 贴底才跟；用户翻上去之后 stickyRef 已经是 false，再长什么都不做。
  //
  // 三种"变了"要分开处理，以前它们全被当成一件事：
  //   切会话（要重设阅读位置）｜ 末尾追加（贴在底就跟）｜ 开头插入（不能动用户的视野）
  useLayoutEffect(() => {
    const prevCount = countRef.current;
    const prevFirst = firstIdRef.current;
    const prevLast = lastIdRef.current;
    const prevSession = sessionRef.current;
    const first = messages[0]?.id;
    const last = messages[messages.length - 1]?.id;
    countRef.current = messages.length;
    firstIdRef.current = first;
    lastIdRef.current = last;
    sessionRef.current = session;

    // 切会话：会话 id 变了最准（换会话后第一条也可能恰好一样——两个空对话的第一条
    // 都是 undefined，长度也一样）；没换会话但整段被换掉（清空重来 / 重写截断）时，
    // 条数变少且首末都变了，也算。
    const switched = session !== prevSession
      || (messages.length < prevCount && prevFirst !== first && prevLast !== last);
    // 上一帧内容盒的高度 —— "往前补"要拿它当基线算补偿量。它在下面那条
    // 无依赖的 layout effect 里每次回写。
    const before = heightRef.current;

    // 开头插入：末尾那条没动、条数变多 —— 这正是「更早还有 N 条，点这里加载」。
    // 用**末尾**当判据而不是"第一条变了"：以前写成"第一条变了 = 切会话"，于是 loadOlder
    // 被误判成切会话，sticky 被打成 true 并 scrollTop=scrollHeight —— 用户点的是"往上看"，
    // 结果被一脚踹到最底部。这就是那只真 bug。
    const prepended = !switched && prevCount > 0 && messages.length > prevCount && prevLast === last;

    if (switched || (prevCount === 0 && messages.length > 0)) stickyRef.current = true;

    if (prepended) {
      // 往前补：新增内容在**上面**，视口锚点是 scrollTop 的绝对值 —— 不补偿的话
      // 用户正读的那段会被顶到下面去（读长会话时最难受的一种）。
      // 补偿量 = 内容盒变高了多少；layout effect 里新消息已经进 DOM 并排过版了，
      // 所以直接量 scrollHeight 就得到新高度，减去上一帧记的基线就是插进来的那截。
      const el = scrollRef.current;
      const content = contentRef.current;
      if (el && content) {
        const grown = content.scrollHeight - before;
        if (grown > 0) writeTop(el, el.scrollTop + grown);
      }
      // 往前补**不改变** sticky：本来贴着底就继续贴（等 follow 补底部），
      // 本来翻在上面就留在上面。
      if (stickyRef.current) follow();
      return;
    }

    if (!stickyRef.current) {
      setStuck(false);
      return;
    }
    // 程序自己写 scrollTop 会触发 onScroll：贴底判定本来就在容差内，不会把自己判成"翻上去了"
    setStuck(true);
    follow();
  }, [messages, running, session, follow, writeTop]);

  // 内容盒高度每次都记下来（layout 阶段 DOM 已是最新）。放在单独的 layout effect 里
  // 而不是上面那个分支里：三条出路（往前补 / 不贴底 / 贴底跟随）都要更新基线，
  // 漏一条下次"往前补"就会拿一个过期的高度去算补偿量，视野会跳。
  useLayoutEffect(() => {
    const content = contentRef.current;
    if (content) heightRef.current = content.scrollHeight;
  });

  // 图片解码、代码块撑开、字体置换会在 messages 不变时改变高度，
  // 只在"贴底"时补一次，免得内容一高就把翻历史的用户拽下去。
  // 观察的是**内容盒子**：原先同时 observe 视口，窗口一缩放就跟着触发，
  // 而缩放时正文列的高度其实没变，那次跟随等于白做一次同步重排。
  useEffect(() => {
    const content = contentRef.current;
    if (!content || typeof ResizeObserver === 'undefined') return;
    const ro = new ResizeObserver(() => {
      // 高度没变就别动 scrollTop（观察器在初次订阅时必来一次）
      const height = content.scrollHeight;
      const changed = height !== observedRef.current;
      observedRef.current = height;
      if (stickyRef.current && changed) follow();
    });
    ro.observe(content);
    return () => ro.disconnect();
  }, [follow]);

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
                  // `auto` 关键字让浏览器记住这个条目上次排出来的真实高度，而不是永远按
                  // 120px 估。没有它，长会话往回滚时每条都按固定估值占位、滚过去又跳成真高，
                  // 滚动条会一阵一阵地蹦（"滚下去又弹回来"就是它）。
                  containIntrinsicSize: 'auto 120px',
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
