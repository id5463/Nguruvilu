import { useCallback, useLayoutEffect, useRef, useState } from "react";

export type InputProps = {
  value: string;
  onChange: (value: string) => void;
  placeholder?: string;
  multiline?: boolean;
  onSubmit?: () => void;
};

const MAX_LINES = 6;

const base: React.CSSProperties = {
  width: "100%",
  boxSizing: "border-box",
  font: "inherit",
  lineHeight: 1.5,
  color: "var(--fg)",
  background: "var(--bg)",
  border: "1px solid var(--border)",
  borderRadius: 8,
  padding: "8px 10px",
  outline: "none",
  resize: "none",
};

// 焦点环用 outline：和 border 分开，改状态时不触发 shorthand 冲突
const ring: React.CSSProperties = {
  outline: "2px solid var(--accent)",
  outlineOffset: "1px",
};

export default function Input({
  value,
  onChange,
  placeholder,
  multiline = false,
  onSubmit,
}: InputProps) {
  const area = useRef<HTMLTextAreaElement>(null);
  const [focused, setFocused] = useState(false);

  // 高度跟着内容走，到 6 行封顶，之后内部滚动
  const fit = useCallback(() => {
    const el = area.current;
    if (!el) return;
    const cs = getComputedStyle(el);
    const line = parseFloat(cs.lineHeight) || parseFloat(cs.fontSize) * 1.5;
    const pad = parseFloat(cs.paddingTop) + parseFloat(cs.paddingBottom);
    const borders =
      parseFloat(cs.borderTopWidth || "0") +
      parseFloat(cs.borderBottomWidth || "0");
    el.style.height = "auto";
    const need = el.scrollHeight + borders;
    const max = line * MAX_LINES + pad + borders;
    el.style.height = `${Math.min(need, max)}px`;
    el.style.overflowY = need > max ? "auto" : "hidden";
  }, []);

  useLayoutEffect(() => {
    if (multiline) fit();
  }, [multiline, value, fit]);

  useLayoutEffect(() => {
    if (!multiline) return;
    window.addEventListener("resize", fit); // 宽度变了行数也变
    return () => window.removeEventListener("resize", fit);
  }, [multiline, fit]);

  function onKeyDown(e: React.KeyboardEvent) {
    if (e.key !== "Enter" || e.shiftKey) return;
    if (e.nativeEvent.isComposing) return; // 输入法选字时的 Enter 不算提交
    e.preventDefault();
    onSubmit?.();
  }

  const common = {
    value,
    placeholder,
    onChange: (e: React.ChangeEvent<HTMLInputElement | HTMLTextAreaElement>) =>
      onChange(e.target.value),
    onKeyDown,
    onFocus: () => setFocused(true),
    onBlur: () => setFocused(false),
    style: focused ? { ...base, ...ring } : base,
  };

  return multiline ? (
    <textarea ref={area} rows={1} spellCheck={false} {...common} />
  ) : (
    <input type="text" {...common} />
  );
}
