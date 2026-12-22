import { useCallback, useLayoutEffect, useRef, useState } from "react";
import type { CSSProperties, KeyboardEvent } from "react";
import Button from "./Button";

export type ComposerProps = {
  onSend: (text: string) => void;
  onCancel: () => void;
  running: boolean;
  disabled?: boolean;
};

const MAX_LINES = 6;

// 卡片式：整块是一个圆角容器，输入框本身不带边框，聚焦时由容器给光圈。
const wrap: CSSProperties = {
  display: "flex",
  alignItems: "flex-end",
  gap: 8,
  padding: 8,
  borderRadius: 14,
  border: "1px solid var(--border, #e3e6ea)",
  background: "var(--bg, #fff)",
  boxShadow: "0 1px 2px rgba(0,0,0,.04)",
  transition: "border-color .12s, box-shadow .12s",
};

const wrapBusy: CSSProperties = {
  ...wrap,
  borderColor: "var(--accent, #2f6feb)",
  boxShadow: "0 0 0 3px color-mix(in srgb, var(--accent, #2f6feb) 16%, transparent)",
};

const area: CSSProperties = {
  flex: 1,
  minWidth: 0,
  boxSizing: "border-box",
  resize: "none",
  overflowY: "hidden",
  padding: "9px 11px",
  font: "inherit",
  lineHeight: 1.5,
  color: "var(--fg)",
  background: "transparent",
  border: 0,
  borderRadius: 8,
  outline: "none",
};

const num = (v: string) => {
  const n = parseFloat(v);
  return Number.isFinite(n) ? n : 0;
};

export function Composer({
  onSend,
  onCancel,
  running,
  disabled = false,
}: ComposerProps) {
  const [text, setText] = useState("");
  const [focused, setFocused] = useState(false);
  const ref = useRef<HTMLTextAreaElement>(null);

  // 高度跟着内容走，到 6 行封顶，再长就在框里滚 —— 和 Input 的算法一致，免得两处不一样高
  const fit = useCallback(() => {
    const el = ref.current;
    if (!el) return;
    const cs = getComputedStyle(el);
    // 多数浏览器 lineHeight 已算成像素；有环境给的是倍数，乘回字号才是行高
    const font = num(cs.fontSize) || 16;
    const raw = num(cs.lineHeight);
    const line = raw >= font * 0.5 ? raw : (raw || 1.5) * font;
    // scrollHeight 含内边距不含边框，而 height 是 border-box，所以只补边框
    const frame = num(cs.borderTopWidth) + num(cs.borderBottomWidth);
    const pad = num(cs.paddingTop) + num(cs.paddingBottom);
    el.style.height = "auto";
    const need = el.scrollHeight + frame;
    const max = line * MAX_LINES + pad + frame;
    el.style.height = `${Math.min(need, max)}px`;
    el.style.overflowY = need > max ? "auto" : "hidden";
  }, []);

  useLayoutEffect(fit, [fit, text]);

  const trimmed = text.trim();
  const ready = !disabled && !running && trimmed !== "";

  const send = useCallback(() => {
    if (disabled || running || text.trim() === "") return;
    onSend(text.trim());
    setText("");
    ref.current?.focus();
  }, [disabled, running, text, onSend]);

  function onKeyDown(e: KeyboardEvent<HTMLTextAreaElement>) {
    if (e.key !== "Enter" || e.shiftKey) return;
    if (e.nativeEvent.isComposing) return; // 输入法选字时的 Enter 是选词，不是发送
    // 发不出去的时候（这一轮还在跑 / 输入框被禁用）不要把 Enter 吞掉：
    // 以前无条件 preventDefault，于是"正在回应…可以继续输入"是个空头承诺 ——
    // 用户在正在跑的这一轮里敲了一行，按 Enter 既不发也不换行，看着像按键坏了。
    if (!ready) return;
    e.preventDefault();
    send();
  }

  return (
    <div style={focused || running ? wrapBusy : wrap} data-running={running || undefined}>
      <textarea
        ref={ref}
        rows={1}
        value={text}
        aria-label="消息输入"
        aria-busy={running || undefined}
        spellCheck
        disabled={disabled}
        placeholder={running ? "正在回应…可以继续输入" : "给 Nguruvilu 发消息，Enter 发送"}
        style={area}
        onChange={(e) => setText(e.target.value)}
        onKeyDown={onKeyDown}
        onFocus={() => setFocused(true)}
        onBlur={() => setFocused(false)}
      />
      <Button
        kind={running ? "danger" : "primary"}
        disabled={disabled || (!running && !ready)}
        title={running ? "停止当前回合" : "发送（Enter）"}
        onClick={() => (running ? onCancel() : send())}
      >
        {running ? "停止" : "发送"}
      </Button>
    </div>
  );
}

// Button / Input 有的地方用具名有的用默认，这里两个都给，App 里怎么引都不会断
export default Composer;
