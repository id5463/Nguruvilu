import { useCallback, useEffect, useState } from 'react';
import type { CSSProperties } from 'react';
import { apply as applyTheme, current as currentTheme } from '../app/theme';
import type { Choice } from '../app/theme';

// 设置页。
//
// # 为什么它必须存在
//
// 在这之前，改模型要手写 settings.json、改个颜色要改 CSS、连 api_key 都得开记事本。
// 一个程序如果"能跑但没法配置"，那它对使用者来说就是不可用的 —— 而这类缺口不会
// 报错，它只是让每个新用户卡在第一步。
//
// # 两条约定
//
// 1. **api_key 只显示有没有**。内核那边推上来的是一句 `①②③…⑨⑩` 这样的掩码，真值
//    永远不进浏览器 —— 页面上一份真 key 就等于它躺在任何一个打开的开发者工具里。
//    所以这一栏是空的就表示"不改"，填了就覆盖。
// 2. **保存是整份提交**。内核只认白名单里的键，界面这边把没动过的字段按原值回填，
//    于是"保存一次把别的设置抹掉"这件事不会发生。

interface Settings {
  model?: string
  base_url?: string
  proxy?: string
  context_window?: number
  max_output_tokens?: number
  compact_percent?: number
  reasoning_effort?: string
  tool_timeout_secs?: number
  has_api_key?: boolean
  api_key_hint?: string
  file?: string
  model_options?: string[]
}

const FIELDS: { key: keyof Settings; label: string; kind: 'text' | 'number'; hint?: string }[] = [
  { key: 'model', label: '模型', kind: 'text', hint: '厂商/型号，例如 deepseek/deepseek-v4.1-flash' },
  { key: 'base_url', label: '接口地址', kind: 'text', hint: '留空则用厂商默认地址' },
  { key: 'proxy', label: '代理', kind: 'text', hint: '例如 http://127.0.0.1:7897，留空则直连' },
  { key: 'context_window', label: '上下文窗口', kind: 'number', hint: 'token 数' },
  { key: 'max_output_tokens', label: '最大输出', kind: 'number', hint: 'token 数' },
  { key: 'compact_percent', label: '压缩阈值', kind: 'number', hint: '占窗口的百分比，到这条线开始压缩' },
  { key: 'tool_timeout_secs', label: '工具超时', kind: 'number', hint: '秒' },
];

const THEMES: { value: Choice; label: string }[] = [
  { value: 'system', label: '跟随系统' },
  { value: 'light', label: '浅色' },
  { value: 'dark', label: '深色' },
];

export function Settings({ open, onClose }: { open: boolean; onClose: () => void }) {
  const [loaded, setLoaded] = useState<Settings | null>(null);
  const [draft, setDraft] = useState<Record<string, string>>({});
  const [apiKey, setApiKey] = useState('');
  const [theme, setTheme] = useState<Choice>(currentTheme());
  const [note, setNote] = useState<{ ok: boolean; text: string } | null>(null);
  const [busy, setBusy] = useState(false);

  const load = useCallback(async () => {
    setNote(null);
    try {
      const response = await fetch('/api/settings', { cache: 'no-store' });
      if (!response.ok) throw new Error(`HTTP ${response.status}`);
      const body = (await response.json()) as Settings;
      setLoaded(body);
      const next: Record<string, string> = {};
      for (const field of FIELDS) {
        const value = body[field.key];
        next[field.key] = value === undefined || value === null ? '' : String(value);
      }
      setDraft(next);
      setApiKey('');
    } catch (e) {
      setLoaded(null);
      setNote({ ok: false, text: `读不到设置：${e instanceof Error ? e.message : String(e)}` });
    }
  }, []);

  useEffect(() => {
    if (open) void load();
  }, [open, load]);

  const save = async () => {
    setBusy(true);
    setNote(null);
    try {
      const patch: Record<string, unknown> = {};
      for (const field of FIELDS) {
        const raw = (draft[field.key] ?? '').trim();
        if (field.kind === 'number') {
          if (raw === '') continue;
          const number = Number(raw);
          if (!Number.isFinite(number)) throw new Error(`${field.label} 不是数字`);
          patch[field.key] = number;
        } else if (raw !== '') {
          patch[field.key] = raw;
        }
      }
      // 空就意味着"不改"：真值从来不在页面上。
      if (apiKey.trim() !== '') patch.api_key = apiKey.trim();

      const response = await fetch('/api/settings', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify(patch),
      });
      const body = (await response.json().catch(() => ({}))) as { error?: string; queued?: boolean };
      if (!response.ok) throw new Error(body.error ?? `HTTP ${response.status}`);
      // 主题是本地的，不进内核。
      applyTheme(theme);
      setNote({ ok: true, text: '已保存，下一轮对话生效' });
      setApiKey('');
      window.setTimeout(() => { void load(); }, 600);
    } catch (e) {
      setNote({ ok: false, text: e instanceof Error ? e.message : String(e) });
    } finally {
      setBusy(false);
    }
  };

  if (!open) return null;

  return (
    <div style={S.mask} role="dialog" aria-modal="true" aria-label="设置" onMouseDown={(e) => { if (e.target === e.currentTarget) onClose(); }}>
      <div style={S.panel}>
        <div style={S.head}>
          <strong style={{ fontSize: 14 }}>设置</strong>
          <button type="button" style={S.close} onClick={onClose}>关闭</button>
        </div>

        <div style={S.body}>
          {FIELDS.map((field) => (
            <label key={String(field.key)} style={S.row}>
              <span style={S.label}>{field.label}</span>
              <input
                style={S.input}
                type={field.kind === 'number' ? 'number' : 'text'}
                value={draft[String(field.key)] ?? ''}
                placeholder={field.hint ?? ''}
                onChange={(e) => setDraft({ ...draft, [String(field.key)]: e.target.value })}
              />
              {field.key === 'model' && loaded?.model_options && (
                <span style={S.chips}>
                  {loaded.model_options.map((one) => (
                    <button
                      key={one}
                      type="button"
                      style={S.chip}
                      onClick={() => setDraft({ ...draft, model: one })}
                    >
                      {one.split('/').pop()}
                    </button>
                  ))}
                </span>
              )}
            </label>
          ))}

          <label style={S.row}>
            <span style={S.label}>API Key</span>
            <input
              style={S.input}
              type="password"
              value={apiKey}
              placeholder={loaded?.has_api_key ? `已设置（${loaded.api_key_hint ?? '已配置'}），留空不改` : '还没设置'}
              onChange={(e) => setApiKey(e.target.value)}
            />
          </label>

          <label style={S.row}>
            <span style={S.label}>主题</span>
            <span style={S.chips}>
              {THEMES.map((one) => (
                <button
                  key={one.value}
                  type="button"
                  style={theme === one.value ? { ...S.chip, ...S.chipOn } : S.chip}
                  onClick={() => { setTheme(one.value); applyTheme(one.value); }}
                >
                  {one.label}
                </button>
              ))}
            </span>
          </label>

          {loaded?.file && <div style={S.file}>设置文件：{loaded.file}</div>}
          {note && <div style={note.ok ? S.ok : S.bad}>{note.text}</div>}
        </div>

        <div style={S.foot}>
          <button type="button" style={S.ghost} onClick={() => { void load(); }}>重新读</button>
          <button type="button" style={busy ? { ...S.primary, opacity: 0.6 } : S.primary} disabled={busy} onClick={() => { void save(); }}>
            {busy ? '保存中…' : '保存'}
          </button>
        </div>
      </div>
    </div>
  );
}

const S: Record<string, CSSProperties> = {
  mask: {
    position: 'fixed', inset: 0, background: 'rgba(0,0,0,0.35)',
    display: 'flex', alignItems: 'center', justifyContent: 'center', zIndex: 30,
  },
  panel: {
    width: 'min(620px, 92vw)', maxHeight: '86vh', display: 'flex', flexDirection: 'column',
    background: 'var(--bg,#fff)', color: 'var(--fg,#1a1c1f)',
    border: '1px solid var(--border,#e3e6ea)', borderRadius: 14, overflow: 'hidden',
    boxShadow: '0 18px 50px rgba(0,0,0,0.22)',
  },
  head: {
    display: 'flex', alignItems: 'center', justifyContent: 'space-between',
    padding: '12px 16px', borderBottom: '1px solid var(--border,#e3e6ea)',
  },
  close: { border: 0, background: 'transparent', color: 'var(--muted,#6b7280)', cursor: 'pointer', fontSize: 12 },
  body: { padding: '6px 16px 14px', overflow: 'auto', display: 'flex', flexDirection: 'column', gap: 10 },
  row: { display: 'flex', flexDirection: 'column', gap: 4 },
  label: { fontSize: 12, color: 'var(--muted,#6b7280)' },
  input: {
    padding: '7px 10px', fontSize: 13, borderRadius: 8,
    border: '1px solid var(--border,#e3e6ea)', background: 'var(--bg,#fff)', color: 'inherit',
  },
  chips: { display: 'flex', flexWrap: 'wrap', gap: 6, marginTop: 2 },
  chip: {
    padding: '3px 8px', fontSize: 11, borderRadius: 999, cursor: 'pointer',
    border: '1px solid var(--border,#e3e6ea)', background: 'transparent', color: 'var(--muted,#6b7280)',
  },
  chipOn: { background: 'var(--accent-soft,#eef2ff)', color: 'var(--accent,#2f6feb)', borderColor: 'var(--accent,#2f6feb)' },
  file: { fontSize: 11, color: 'var(--muted,#6b7280)', wordBreak: 'break-all' },
  ok: { fontSize: 12, color: 'var(--accent,#2f6feb)' },
  bad: { fontSize: 12, color: '#d33a3a' },
  foot: {
    display: 'flex', justifyContent: 'flex-end', gap: 8,
    padding: '12px 16px', borderTop: '1px solid var(--border,#e3e6ea)',
  },
  ghost: { padding: '7px 14px', fontSize: 12, borderRadius: 8, cursor: 'pointer', border: '1px solid var(--border,#e3e6ea)', background: 'transparent', color: 'inherit' },
  primary: { padding: '7px 16px', fontSize: 12, borderRadius: 8, cursor: 'pointer', border: 0, background: 'var(--accent,#2f6feb)', color: '#fff' },
};

export default Settings;
