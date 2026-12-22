import { useEffect, useState } from 'react';
import type { Session } from '../types';

export type SidebarProps = {
  sessions: Session[];
  active: string | null;
  onOpen: (id: string) => void;
  onNew: () => void;
};

const DAY = 86400000;

/** 相对时间。列表里"3 分钟前"比"1 条"有用得多：条数几乎永远是 1。 */
function when(ms: number): string {
  if (!Number.isFinite(ms) || ms <= 0) return '';
  const age = Date.now() - ms;
  if (age < 60_000) return '刚刚';
  if (age < 3_600_000) return `${Math.floor(age / 60_000)} 分钟前`;
  if (age < DAY) return `${Math.floor(age / 3_600_000)} 小时前`;
  return `${Math.floor(age / DAY)} 天前`;
}

const CSS = `
.ngu-sidebar{display:flex;flex-direction:column;gap:14px;height:100%;box-sizing:border-box;
  min-width:0;padding:12px 10px;overflow-y:auto;
  background:var(--panel,#141414);border-right:1px solid var(--border,#3a3a3a);color:var(--fg,#e8e8e8)}
.ngu-sidebar-new{flex:none;width:100%;padding:9px 12px;border:1px solid var(--border,#3a3a3a);
  border-radius:9px;background:var(--accent,#4c8dff);color:var(--bg,#fff);font:inherit;font-weight:600;
  cursor:pointer;transition:filter .12s ease}
.ngu-sidebar-new:hover{filter:brightness(1.1)}
.ngu-sidebar-new:focus-visible{outline:2px solid var(--accent,#4c8dff);outline-offset:2px}
.ngu-sidebar-group{display:flex;flex-direction:column;gap:2px}
.ngu-sidebar-label{margin:0 0 2px;padding:0 4px;font-size:12px;font-weight:600;letter-spacing:.04em;
  color:var(--muted,#8a8a8a)}
/* 分组标签吸顶：对话多了滚下去，仍知道自己在"今天/昨天/更早"哪一组。 */
.ngu-sidebar .ngu-sidebar-group{position:relative}
.ngu-sidebar .ngu-sidebar-label{position:sticky;top:0;z-index:1;
  background:var(--bg,#fff);padding-top:4px;padding-bottom:4px}
.ngu-sidebar-item{display:flex;align-items:center;gap:8px;width:100%;min-width:0;padding:8px 10px;
  border:1px solid transparent;border-radius:8px;background:none;color:inherit;font:inherit;
  text-align:left;cursor:pointer;transition:background-color .12s ease}
.ngu-sidebar-item:hover{background:var(--hover,rgba(255,255,255,.06))}
.ngu-sidebar-item:focus-visible{outline:2px solid var(--accent,#4c8dff);outline-offset:-2px}
.ngu-sidebar-item[data-active]{background:var(--active,rgba(76,141,255,.16));
  border-color:var(--accent,#4c8dff)}
.ngu-sidebar-title{flex:1;min-width:0;overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
/* 空对话（只有 header、一句都没说过）：内核清单一直带 empty 字段，这里以前不读它 ——
   于是"刚点新对话还没发话"的行和聊了几十轮的行同字号、同颜色、同权重。只做视觉分层：
   标题降一档灰 + 斜体 + 一枚「空」小标；排序语义一个字都不动（仍是按 mtime 分组）。 */
.ngu-sidebar-item[data-empty] .ngu-sidebar-title{color:var(--muted,#8a8a8a);font-style:italic}
.ngu-sidebar-tag{flex:none;padding:0 5px;border:1px solid var(--border,#3a3a3a);border-radius:999px;
  font-size:10.5px;line-height:1.5;color:var(--muted,#8a8a8a)}
.ngu-sidebar-meta{flex:none;display:flex;align-items:center;gap:6px;font-size:12px;
  color:var(--muted,#8a8a8a);font-variant-numeric:tabular-nums}
.ngu-sidebar-dot{width:7px;height:7px;border-radius:50%;background:var(--ok,#3fb950);
  box-shadow:0 0 0 3px rgba(63,185,80,.18);animation:ngu-sidebar-pulse 1.4s ease-in-out infinite}
.ngu-sidebar-empty{padding:12px 6px;font-size:13px;color:var(--muted,#8a8a8a)}
.ngu-sidebar-toggle{position:fixed;top:12px;left:12px;z-index:32;display:none;align-items:center;
  padding:7px 10px;border:1px solid var(--border,#3a3a3a);border-radius:9px;
  background:var(--panel,#141414);color:var(--fg,#e8e8e8);font:inherit;cursor:pointer}
.ngu-sidebar-toggle:focus-visible{outline:2px solid var(--accent,#4c8dff);outline-offset:2px}
.ngu-sidebar-scrim{display:none;position:fixed;inset:0;z-index:29;background:rgba(0,0,0,.5)}
@keyframes ngu-sidebar-pulse{50%{opacity:.45}}
@media (max-width:767px){
  .ngu-sidebar-toggle{display:inline-flex}
  .ngu-sidebar-scrim{display:block}
  .ngu-sidebar{position:fixed;top:0;bottom:0;left:0;z-index:30;width:min(84vw,300px);
    transform:translateX(-101%);transition:transform .22s ease;box-shadow:2px 0 24px rgba(0,0,0,.5)}
  .ngu-sidebar[data-open]{transform:none}
}
/* 被 Layout 装进它的抽屉里时，滑出和遮罩已经由外层负责：再来一套就会两层遮罩、
   且在抽屉关着时浮出一个按钮。CSS 判祖先是唯一的同步判定，不用等挂载。 */
.nv-sidebar .ngu-sidebar-toggle,
.nv-sidebar .ngu-sidebar-scrim{display:none}
.nv-sidebar .ngu-sidebar{position:static;width:100%;transform:none;box-shadow:none}
@media (prefers-reduced-motion:reduce){
  .ngu-sidebar{transition:none}
  .ngu-sidebar-dot{animation:none}
}
`;

// 空对话 = 只有 header、一句都没说过（内核 `lua/session/list.lua` 的 `empty`）。
//
// 为什么在这里自己取字段而不是等 `types.ts` 的 `Session` 加 `empty`：那是另一处的
// 类型声明，我这一轮不改它；而这个判定只在本文件用，`as` 一次比改一个共享类型安全
// （拿不到字段时按"不空"处理 —— 老内核/别处来的清单不带它，那时保持原样最不奇怪）。
function isEmpty(s: Session): boolean {
  return (s as { empty?: unknown }).empty === true;
}

// 列表记的是「条数」，会话读出来的是数组：两种形状都认，这里只管显示
function count(s: Session): number {
  const m: unknown = s.messages;
  return Array.isArray(m) ? m.length : typeof m === 'number' ? m : 0;
}

function stamp(s: Session): number {
  // 排序用**文件最后写入时间**（内核给的 mtime，秒）。
  //
  // 这里以前只认 `updated_at`，而那是会话头里的**创建时间** —— 于是界面把内核
  // 排好的"最近聊过"又按创建时间重排回去，刚聊的对话永远上不去（用户说的
  // "近期对话没有置顶"）。
  if (typeof s.mtime === "number" && s.mtime > 0) return s.mtime * 1000;
  const v: unknown = s.updated_at;
  if (typeof v !== "string") return 0;
  const at = Date.parse(v);
  return Number.isFinite(at) ? at : 0;
}

// 按本地零点折算的天号：时钟是 UTC 字符串，分组却要按用户眼里的「今天」
function dayNumber(ms: number): number {
  const d = new Date(ms);
  d.setHours(0, 0, 0, 0);
  return Math.round(d.getTime() / DAY);
}

function groupByDay(sessions: Session[]): { label: string; items: Session[] }[] {
  const today = dayNumber(Date.now());
  const buckets = [
    { label: '今天', items: [] as Session[] },
    { label: '昨天', items: [] as Session[] },
    { label: '更早', items: [] as Session[] },
  ];
  const sorted = [...sessions].sort((a, b) => stamp(b) - stamp(a));
  for (const s of sorted) {
    const day = dayNumber(stamp(s));
    // 时钟偏差会让「未来」的会话冒出来，归到今天比扔进更早更不奇怪
    buckets[day >= today ? 0 : day === today - 1 ? 1 : 2].items.push(s);
  }
  return buckets.filter((b) => b.items.length > 0);
}

export function Sidebar({ sessions, active, onOpen, onNew }: SidebarProps) {
  const [open, setOpen] = useState(false);
  const close = () => setOpen(false);

  // 抽屉盖住界面时 Esc 要能退出来，否则窄屏上只能靠点遮罩
  useEffect(() => {
    if (!open) return;
    const onKey = (e: KeyboardEvent) => {
      if (e.key === 'Escape') setOpen(false);
    };
    window.addEventListener('keydown', onKey);
    return () => window.removeEventListener('keydown', onKey);
  }, [open]);

  const groups = groupByDay(sessions);

  return (
    <>
      <style>{CSS}</style>
      <button
        type="button"
        className="ngu-sidebar-toggle"
        aria-label="打开会话列表"
        aria-expanded={open}
        onClick={() => setOpen(true)}
      >
        ☰
      </button>
      {open && <div className="ngu-sidebar-scrim" onClick={close} aria-hidden="true" />}
      <aside className="ngu-sidebar" data-open={open || undefined} aria-label="会话列表">
        <div className="ngu-sidebar-group">
          <button
            type="button"
            className="ngu-sidebar-new"
            onClick={() => {
              onNew();
              close();
            }}
          >
            ＋ 新对话
          </button>
        </div>
        {groups.length === 0 && <p className="ngu-sidebar-empty">还没有会话</p>}
        {groups.map((g) => (
          <section className="ngu-sidebar-group" key={g.label}>
            <h2 className="ngu-sidebar-label">{g.label}</h2>
            {g.items.map((s) => (
              <button
                type="button"
                key={s.id}
                className="ngu-sidebar-item"
                data-active={(s.id === active) || undefined}
                data-empty={isEmpty(s) || undefined}
                aria-current={s.id === active ? 'true' : undefined}
                title={
                  isEmpty(s)
                    ? `${s.title} · 空对话（还没发过消息）`
                    : s.running
                      ? `${s.title} · 运行中`
                      : s.title
                }
                onClick={() => {
                  onOpen(s.id);
                  close();
                }}
              >
                <span className="ngu-sidebar-title">{s.title || '未命名会话'}</span>
                {isEmpty(s) && <span className="ngu-sidebar-tag">空</span>}
                <span className="ngu-sidebar-meta">
                  {s.running && <span className="ngu-sidebar-dot" role="img" aria-label="运行中" />}
                  <span title={`${count(s)} 条消息`}>{when(stamp(s)) || `${count(s)} 条`}</span>
                </span>
              </button>
            ))}
          </section>
        ))}
      </aside>
    </>
  );
}
