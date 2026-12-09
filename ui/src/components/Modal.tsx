import { useEffect, useId, useRef } from 'react';
import type { CSSProperties, MouseEvent as ReactMouseEvent, ReactNode } from 'react';
import { createPortal } from 'react-dom';

export interface ModalProps {
  open: boolean;
  onClose: () => void;
  title?: string;
  children?: ReactNode;
}

const FOCUSABLE =
  'a[href],button:not([disabled]),input:not([disabled]),select:not([disabled]),textarea:not([disabled]),[tabindex]:not([tabindex="-1"])';

// 打开中的弹层，最后一个才算"最上层"。Esc 只关最上层，否则嵌套弹层一次全关。
const layers: object[] = [];

// 只在最外层弹层拿到锁时记一次原值，收起前不覆盖它：先关下层再关上层时，
// 上层若记的是"hidden"，页面滚动就再也解不开了。
let savedOverflow: string | null = null;

const focusRing =
  '[data-ngu-modal] :is(a,button,input,select,textarea,[tabindex]):focus-visible{outline:2px solid var(--accent,#4c8bf5);outline-offset:2px}[data-ngu-modal]:focus-visible{outline:2px solid var(--accent,#4c8bf5);outline-offset:-2px}';

const scrim: CSSProperties = {
  position: 'fixed', inset: 0, zIndex: 1000, padding: 16,
  display: 'flex', alignItems: 'center', justifyContent: 'center',
  background: 'rgba(0,0,0,.45)',
};

const panel: CSSProperties = {
  boxSizing: 'border-box', width: '100%', maxWidth: 560, padding: 20,
  maxHeight: 'calc(100vh - 48px)', overflow: 'auto', borderRadius: 10,
  border: '1px solid var(--border,#d0d0d0)', boxShadow: '0 12px 40px rgba(0,0,0,.25)',
  background: 'var(--bg,#fff)', color: 'var(--fg,#111)',
};

const heading: CSSProperties = { margin: '0 0 12px', fontSize: 16, fontWeight: 600 };

export function Modal({ open, onClose, title, children }: ModalProps) {
  const panelRef = useRef<HTMLDivElement>(null);
  const openerRef = useRef<Element | null>(null);
  const layerRef = useRef<object | null>(null);
  const onCloseRef = useRef(onClose);
  onCloseRef.current = onClose;
  const titleId = useId();

  useEffect(() => {
    if (!open) return;
    const el = panelRef.current;
    const layer = layerRef.current ?? (layerRef.current = {});
    openerRef.current = document.activeElement;

    layers.push(layer);
    if (layers.length === 1) savedOverflow = document.body.style.overflow;
    document.body.style.overflow = 'hidden';

    const target =
      el?.querySelector<HTMLElement>('[data-autofocus]') ?? el?.querySelector<HTMLElement>(FOCUSABLE);
    (target ?? el)?.focus();

    const onKeyDown = (e: KeyboardEvent) => {
      if (layers[layers.length - 1] !== layer) return;
      if (e.key === 'Escape') {
        e.preventDefault();
        onCloseRef.current();
        return;
      }
      if (e.key !== 'Tab' || !el) return;
      const items = Array.from(el.querySelectorAll<HTMLElement>(FOCUSABLE));
      const active = document.activeElement;
      if (items.length === 0) {
        e.preventDefault();
        el.focus();
        return;
      }
      const first = items[0];
      const last = items[items.length - 1];
      if (e.shiftKey && (active === first || !el.contains(active))) {
        e.preventDefault();
        last.focus();
      } else if (!e.shiftKey && (active === last || !el.contains(active))) {
        e.preventDefault();
        first.focus();
      }
    };
    document.addEventListener('keydown', onKeyDown, true);

    return () => {
      document.removeEventListener('keydown', onKeyDown, true);
      const i = layers.indexOf(layer);
      if (i >= 0) layers.splice(i, 1);
      if (layers.length === 0) {
        document.body.style.overflow = savedOverflow ?? '';
        savedOverflow = null;
      }
      const opener = openerRef.current;
      openerRef.current = null;
      if (opener instanceof HTMLElement && opener.isConnected) opener.focus();
    };
  }, [open]);

  if (!open) return null;

  const onBackdrop = (e: ReactMouseEvent<HTMLDivElement>) => {
    if (e.target === e.currentTarget) onClose();
  };

  return createPortal(
    <div style={scrim} onMouseDown={onBackdrop}>
      <style>{focusRing}</style>
      <div
        ref={panelRef}
        data-ngu-modal=""
        role="dialog"
        aria-modal="true"
        aria-labelledby={title ? titleId : undefined}
        aria-label={title ? undefined : '对话框'}
        tabIndex={-1}
        style={panel}
      >
        {title ? (
          <h2 id={titleId} style={heading}>
            {title}
          </h2>
        ) : null}
        {children}
      </div>
    </div>,
    document.body,
  );
}

export default Modal;
