import { useCallback, useEffect, useId, useState, type ReactNode } from 'react';
import { Slot } from './Slot';

export type Drawer = 'sidebar' | 'details';

export type LayoutProps = {
  sidebar: ReactNode;
  main: ReactNode;
  details?: ReactNode;
  title?: ReactNode;
  /** 受控：不传时抽屉开合由 Layout 自己管 */
  drawer?: Drawer | null;
  onDrawerChange?: (drawer: Drawer | null) => void;
  /** 顶栏右侧的动作（设置这一类）。窄屏时和抽屉按钮并排。 */
  actions?: ReactNode;
  /** 盖在整个界面之上的东西（设置页这类模态框）。不受网格布局影响。 */
  overlay?: ReactNode;
};

const CSS = `
.nv-layout, .nv-bar, .nv-sidebar, .nv-main, .nv-main-inner, .nv-details, .nv-scrim {
  box-sizing: border-box;
}
.nv-layout {
  display: grid;
  /* 100% 而不是 100vh：老 Safari 不认 dvh，也不认"地址栏收起后重算 vh"，
     那样布局会比屏幕高，而 overflow:hidden 又滑不动 —— 输入框就永久看不见。
     现代浏览器下面这行 dvh 覆盖上去，拿到的是动态视口。 */
  height: 100%;
  overflow: hidden;
  grid-template-columns: 288px minmax(0, 1fr) 320px;
  grid-template-rows: 48px minmax(0, 1fr);
  grid-template-areas: "bar bar bar" "sidebar main details";
  min-height: 0;
  background: var(--bg, #fff); color: var(--fg, #111);
}
.nv-layout[data-details="false"] {
  grid-template-columns: 288px minmax(0, 1fr);
  grid-template-areas: "bar bar" "sidebar main";
}
.nv-bar {
  grid-area: bar; display: flex; align-items: center; gap: 0.5rem;
  padding: 0 0.75rem; border-bottom: 1px solid var(--border, #e3e6ea);
  background: var(--bg, #fff);
}
/* 桌面：会话列表是常驻的，不需要汉堡键 */
@media (min-width: 768px) { .nv-bar .nv-toggle { display: none; } }
/* min-width:0：flex:1 的子项默认 min-width 是内容宽，长会话标题会把顶栏往右顶出去
   —— 390px 的手机上，标题 + 设置 + 管理 + 汉堡四个东西加起来比屏还宽。 */
.nv-bar .nv-title { min-width: 0; text-align: left; font-size: 13px; color: var(--fg, #1a1c1f); display: flex; align-items: center; gap: .4rem; }
/* 品牌名固定不缩；只有后面的会话标题缩 —— 小屏上"Nguruvilu / 长标题"里
   该让位的是标题，不是程序名。 */
.nv-bar .nv-brand { flex: none; font-weight: 700; letter-spacing: .01em; }
.nv-bar .nv-sep { flex: none; color: var(--muted, #5f6672); opacity: .6; }
.nv-bar .nv-crumb { flex: 0 1 auto; min-width: 0; color: var(--muted, #5f6672); font-weight: 500; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
.nv-bar .nv-actions { display: flex; align-items: center; gap: 0.375rem; flex: none; }
/* 手机（<768px）：把三个"不读标题也认得出"的东西让位给标题本身。
   实测（视觉 QA 缺陷 9）：390px 上标题只剩 142px，截图里只剩「请帮我把这个项目的构」。
   让位的是：程序名 Nguruvilu（+ 分隔斜杠）、没有详情栏时那个空的 ⓘ 占位
   （它是个 aria-hidden 的空 span，纯占 ~30px）、以及 管理 那边的内边距。
   用户在这一屏最想看的是"这是哪个对话"，不是程序名字。 */
@media (max-width: 767px) {
  .nv-bar .nv-brand, .nv-bar .nv-sep { display: none; }
  /* 没有 details 时那个 span.nv-icon[aria-hidden] 是纯占位，手机上不值得占 30px */
  .nv-bar .nv-icon[aria-hidden="true"] { display: none; }
  .nv-bar .nv-title { gap: 0; }
  .nv-bar .nv-actions { gap: 0.25rem; }
  .nv-bar .nv-actions a { padding: 0 4px !important; font-size: 12px !important; }
}
.nv-sidebar {
  grid-area: sidebar; z-index: 2; min-width: 0; overflow: auto;
  border-right: 1px solid var(--border, #ddd); background: var(--bg, #fff);
}
.nv-main {
  grid-area: main; z-index: 0; min-width: 0; min-height: 0;
  display: flex; flex-direction: column;
  /* 不在这一层滚：滚的是消息列。这层只负责把输入框钉在底部。 */
  overflow: hidden;
}
/* 内层撑满**视口**而不是"内容有多高就多高"：min-height:100% 会让内容一多就
   把输入框推到页面末尾（实测 27 条消息时输入框在 3760px 处，看不见也滑不到）。 */
.nv-main-inner { display: flex; flex-direction: column; flex: 1; min-height: 0; }
.nv-details {
  grid-area: details; z-index: 2; min-width: 0; overflow: auto;
  border-left: 1px solid var(--border, #ddd); background: var(--bg, #fff);
}
.nv-scrim { display: none; }
.nv-icon {
  flex: none; padding: 0.25rem 0.5rem; font: inherit; font-size: 1.125rem; line-height: 1.5;
  color: var(--fg, #111); background: none; border: 1px solid transparent;
  border-radius: 0.375rem; cursor: pointer;
}
.nv-icon[aria-expanded="true"] { background: var(--code-bg, #f2f2f2); }
.nv-title {
  flex: 1; min-width: 0; overflow: hidden; color: var(--muted, #555); font-weight: 600;
  text-align: center; white-space: nowrap; text-overflow: ellipsis;
}
.nv-icon:focus-visible, .nv-scrim:focus-visible {
  outline: 2px solid var(--accent, #2563eb); outline-offset: 2px;
}
@media (max-width: 767px) {
  .nv-layout, .nv-layout[data-details="false"] {
    grid-template-columns: minmax(0, 1fr);
    grid-template-rows: auto minmax(0, 1fr);
    grid-template-areas: "bar" "main";
  }
  .nv-bar {
    grid-area: bar; display: flex; align-items: center; gap: 0.5rem;
    padding: 0.375rem 0.5rem; border-bottom: 1px solid var(--border, #ddd);
  }
  /* 抽屉叠在主区之上：同占 "main" 区，靠 z-index 分层 */
  .nv-sidebar, .nv-details {
    grid-area: main; height: 100%; visibility: hidden;
    transition: transform 0.2s ease, visibility 0.2s;
  }
  .nv-sidebar { justify-self: start; width: min(280px, 85vw); transform: translateX(-100%); }
  .nv-details { justify-self: end; width: min(300px, 85vw); transform: translateX(100%); }
  .nv-layout[data-drawer="sidebar"] .nv-sidebar,
  .nv-layout[data-drawer="details"] .nv-details { visibility: visible; transform: none; }
  .nv-layout[data-drawer] .nv-scrim {
    display: block; grid-area: main; z-index: 1; margin: 0; padding: 0;
    border: 0; background: rgb(0 0 0 / 0.4); cursor: pointer;
  }
}
@media (prefers-reduced-motion: reduce) {
  .nv-sidebar, .nv-details { transition: none; }
}
`;

export function Layout({ sidebar, main, details, title, drawer, onDrawerChange, overlay, actions }: LayoutProps) {
  const [ownDrawer, setOwnDrawer] = useState<Drawer | null>(null);
  const openDrawer = drawer === undefined ? ownDrawer : drawer;
  const hasDetails = details != null;
  const ids = useId();

  const setDrawer = useCallback(
    (next: Drawer | null) => {
      if (drawer === undefined) setOwnDrawer(next);
      onDrawerChange?.(next);
    },
    [drawer, onDrawerChange],
  );
  const toggle = (name: Drawer) => setDrawer(openDrawer === name ? null : name);

  useEffect(() => {
    if (!openDrawer) return;
    const onKey = (e: KeyboardEvent) => {
      if (e.key === 'Escape') setDrawer(null);
    };
    window.addEventListener('keydown', onKey);
    return () => window.removeEventListener('keydown', onKey);
  }, [openDrawer, setDrawer]);

  return (
    <div className="nv-layout" data-drawer={openDrawer ?? undefined} data-details={hasDetails}>
      <style>{CSS}</style>
      <header className="nv-bar">
        <button
          type="button"
          className="nv-icon nv-toggle"
          aria-label="会话列表"
          aria-expanded={openDrawer === 'sidebar'}
          aria-controls={`${ids}-sidebar`}
          onClick={() => toggle('sidebar')}
        >
          ☰
        </button>
        <div className="nv-title">
          <span className="nv-brand">Nguruvilu</span>
          {title != null && title !== '' && <span className="nv-sep">/</span>}
          <span className="nv-crumb">{title}</span>
        </div>
        {hasDetails ? (
          <button
            type="button"
            className="nv-icon"
            aria-label="详情"
            aria-expanded={openDrawer === 'details'}
            aria-controls={`${ids}-details`}
            onClick={() => toggle('details')}
          >
            ⓘ
          </button>
        ) : (
          <span className="nv-icon" aria-hidden="true" />
        )}
        <div className="nv-actions">
          {/* 包往顶栏里放东西的地方。这个插槽名以前只在清单里写着、没人渲染 ——
              包注册进去什么都不会出现。 */}
          <Slot name="header.actions" />
          {/* 管理端入口：一个独立页面（不受任何包影响），看所有对话的进程并起停。 */}
          <a
            className="nv-icon"
            href="/console"
            target="_blank"
            rel="noreferrer"
            title="管理端：进程表 / 起停 / 清理"
            aria-label="管理端"
            style={{ textDecoration: 'none', color: 'inherit', fontSize: '13px', padding: '0 6px', lineHeight: '28px' }}
          >
            管理
          </a>
          {actions}
        </div>
      </header>
      <aside className="nv-sidebar" id={`${ids}-sidebar`} aria-label="会话列表">
        {sidebar}
      </aside>
      <div className="nv-main">
        <div className="nv-main-inner">{main}</div>
      </div>
      {hasDetails && (
        <aside className="nv-details" id={`${ids}-details`} aria-label="详情">
          {details}
        </aside>
      )}
      {overlay}
      <button
        type="button"
        className="nv-scrim"
        aria-label="关闭抽屉"
        tabIndex={-1}
        onClick={() => setDrawer(null)}
      />
    </div>
  );
}

export default Layout;
