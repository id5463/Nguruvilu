import { useCallback, useEffect, useMemo, useState } from 'react';
import type { CSSProperties, ReactNode } from 'react';
import { apply as applyTheme, current as currentTheme } from '../app/theme';
import type { Choice } from '../app/theme';

// 设置页（全部配置入口）。
//
// # 为什么它是数据驱动的一棵树
//
// 配置项有二十多个，还有嵌套（tool_output.head_chars、network.requestTimeoutSecs）。
// 手写二十个 <input> 的后果是可预见的：加一个键要改三处，删一个键留一处孤儿。
// 所以这里只维护一份 **schema**：分组 → 子分组 → 字段，值从后端发来的文件层里按
// 点号路径取，保存时再按点号路径回传。
//
// # 三条约定
//
// 1. **api_key 只显示有没有**：内核发的是一句掩码，真值永不进浏览器。
// 2. **显示的是文件那一层**（settings.json 本身），不是合并后的值 —— 合并结果里
//    混着包层和命令行层的覆盖，照着它显示会让人"改完发现没生效"。
// 3. **只提交改动过的键**：整份提交会把界面上没显示的键（比如 packages）一起抹掉。

type Json = null | boolean | number | string | Json[] | { [key: string]: Json };
type Layer = { [key: string]: Json };

interface Payload {
  layer?: Layer
  defaults?: Layer
  file?: string
  has_api_key?: boolean
  api_key_hint?: string
  /** 上一次保存的结果：写了几项、哪些被拒。 */
  last_apply?: { wrote?: number; error?: string | null; at?: number }
}

type Kind = 'text' | 'password' | 'number' | 'bool' | 'select';

interface Field {
  path: string
  label: string
  kind?: Kind
  hint?: string
  options?: string[]
  /** 只在诊断区出现：只读展示。 */
  readonly?: boolean
}

interface Group {
  title: string
  hint?: string
  fields: Field[]
  sections?: Group[]
}

// ---------------------------------------------------------------- schema

const MODEL_CHOICES = ['deepseek/deepseek-v4.1-flash', 'deepseek/deepseek-v4.1', 'anthropic/claude-sonnet-4-5', 'openai/gpt-5.1'];

const GROUPS: Group[] = [
  {
    title: '模型与接口',
    fields: [
      { path: 'model', label: '模型', hint: '厂商/型号', options: MODEL_CHOICES },
      { path: 'base_url', label: '接口地址', hint: '留空用厂商默认' },
      { path: 'api_key', label: 'API Key', kind: 'password' },
      { path: 'reasoning_effort', label: '推理强度', kind: 'select', options: ['', 'low', 'medium', 'high'] },
      { path: 'delivery', label: '流式方式', kind: 'select', options: ['', 'buffered', 'stream'] },
    ],
    sections: [
      {
        title: '连接',
        fields: [
          { path: 'proxy', label: '代理', hint: 'http://127.0.0.1:7897，留空直连' },
          { path: 'stream_idle_secs', label: '流空闲超时', kind: 'number', hint: '秒；多久没数据算断线' },
          { path: 'network.requestTimeoutSecs', label: '请求总超时', kind: 'number', hint: '秒' },
          { path: 'network.retryAttempts', label: '重试次数', kind: 'number' },
          { path: 'network.retryBackoffMs', label: '重试退避', kind: 'number', hint: '毫秒' },
        ],
      },
    ],
  },
  {
    title: '上下文与压缩',
    hint: '压缩会改写历史，阈值改之前想清楚',
    fields: [
      { path: 'context_window', label: '上下文窗口', kind: 'number', hint: 'token' },
      { path: 'max_output_tokens', label: '最大输出', kind: 'number', hint: 'token' },
      { path: 'fallback_context_window', label: '未知模型的窗口', kind: 'number', hint: '查不到模型时用它' },
    ],
    sections: [
      {
        title: '压缩时机',
        fields: [
          { path: 'compact_percent', label: '阈值', kind: 'number', hint: '占窗口的百分比' },
          { path: 'compact_keep_recent', label: '原样保留条数', kind: 'number' },
          { path: 'compact_keep_tokens', label: '保留预算', kind: 'number', hint: 'token；0 = 按窗口 35%' },
          { path: 'compact_min_summarize', label: '最少压几条', kind: 'number', hint: '少于这个数不压' },
        ],
      },
      {
        title: '摘要',
        fields: [
          { path: 'compact_chunk_tokens', label: '分段阈值', kind: 'number', hint: '超过就 map-reduce' },
          { path: 'compact_max_facts', label: '逐字事实条数', kind: 'number' },
        ],
      },
      {
        title: 'token 估算',
        hint: '不同模型的 tokenizer 不一样',
        fields: [
          { path: 'estimate_ascii_per_token', label: '几个 ASCII 字符算 1 token', kind: 'number' },
          { path: 'estimate_per_message', label: '每条消息的固定开销', kind: 'number' },
        ],
      },
    ],
  },
  {
    title: '工具与回合',
    fields: [
      { path: 'max_steps', label: '单回合最多几步', kind: 'number' },
      { path: 'tool_timeout_secs', label: '工具超时', kind: 'number', hint: '秒' },
    ],
    sections: [
      {
        title: '工具输出',
        hint: '过大的回显会被剪短：先留头尾，再考虑整段丢掉',
        fields: [
          { path: 'tool_output.enabled', label: '启用剪枝', kind: 'bool' },
          { path: 'tool_output.head_chars', label: '保留头部字符', kind: 'number' },
          { path: 'tool_output.tail_chars', label: '保留尾部字符', kind: 'number' },
          { path: 'tool_output.keep_recent', label: '最近几条不剪', kind: 'number' },
          { path: 'tool_output.keep_images', label: '保留几张图', kind: 'number' },
        ],
      },
    ],
  },
  {
    title: '子代理',
    fields: [
      { path: 'subagent_max_steps', label: '最多几步', kind: 'number' },
      { path: 'subagent_wall_secs', label: '最长运行', kind: 'number', hint: '秒' },
      { path: 'subagent_max_depth', label: '最大嵌套深度', kind: 'number' },
      { path: 'delegate_cli', label: '用的内核程序', hint: '留空用当前这份' },
    ],
  },
  {
    title: '外部服务',
    fields: [
      { path: 'mcp_timeout_secs', label: 'MCP 超时', kind: 'number', hint: '秒' },
      { path: 'plugin_timeout_secs', label: '插件超时', kind: 'number', hint: '秒' },
      { path: 'job_wait_secs', label: '后台作业等待', kind: 'number', hint: '秒' },
      { path: 'download_timeout_secs', label: '下载超时', kind: 'number', hint: '秒' },
      { path: 'pack_copy_timeout_secs', label: '装包拷贝超时', kind: 'number', hint: '秒' },
    ],
    sections: [
      {
        title: '搜索',
        fields: [
          { path: 'search.provider', label: '提供方', hint: 'tavily…' },
          { path: 'search.apiKey', label: '搜索密钥', kind: 'password' },
          { path: 'search.maxResults', label: '最多结果数', kind: 'number' },
        ],
      },
    ],
  },
  {
    title: '会话与界面',
    fields: [
      { path: 'session_list_count', label: '侧栏列几条', kind: 'number' },
      { path: 'session_open_radius', label: '打开会话时前后取几条', kind: 'number' },
    ],
  },
];

// ---------------------------------------------------------------- 取值

const at = (layer: Layer | undefined, path: string): Json | undefined => {
  let node: Json | undefined = layer;
  for (const part of path.split('.')) {
    if (node === null || typeof node !== 'object' || Array.isArray(node)) return undefined;
    node = (node as Layer)[part];
  }
  return node;
};

const asDraft = (value: Json | undefined): string => {
  if (value === undefined || value === null) return '';
  if (typeof value === 'boolean') return value ? 'true' : 'false';
  if (typeof value === 'object') return JSON.stringify(value);
  return String(value);
};

const parseDraft = (field: Field, raw: string): Json | undefined => {
  if (field.kind === 'bool') return raw === 'true';
  if (raw.trim() === '') return undefined;
  if (field.kind === 'number') {
    const number = Number(raw);
    return Number.isFinite(number) ? number : raw;
  }
  return raw;
};

// ---------------------------------------------------------------- 组件

function Chevron({ open }: { open: boolean }) {
  return <span style={{ ...S.chevron, transform: open ? 'rotate(90deg)' : 'none' }}>▸</span>;
}

function Fold({ title, hint, count, children, depth = 0 }: {
  title: string;
  hint?: string;
  count?: number;
  children: ReactNode;
  depth?: number;
}) {
  const [open, setOpen] = useState(depth === 0);
  return (
    <div style={depth === 0 ? S.group : S.subgroup}>
      <button type="button" style={S.groupHead} onClick={() => setOpen(!open)}>
        <Chevron open={open} />
        <span style={depth === 0 ? S.groupTitle : S.subTitle}>{title}</span>
        {typeof count === 'number' && count > 0 && <span style={S.badge}>{count} 项已改</span>}
        {hint && <span style={S.groupHint}>{hint}</span>}
      </button>
      {open && <div style={depth === 0 ? S.groupBody : S.subBody}>{children}</div>}
    </div>
  );
}

export function Settings({ open, onClose }: { open: boolean; onClose: () => void }) {
  const [payload, setPayload] = useState<Payload | null>(null);
  const [draft, setDraft] = useState<Record<string, string>>({});
  const [apiKey, setApiKey] = useState('');
  const [theme, setTheme] = useState<Choice>(currentTheme());
  const [note, setNote] = useState<{ ok: boolean; text: string } | null>(null);
  const [busy, setBusy] = useState(false);
  // 装了哪些包、哪些停着。单独一条接口（/api/installed），因为它是账本状态，
  // 和"设置文件里那几个键"不是一类东西。
  const [packs, setPacks] = useState<{ name: string; version?: string; enabled?: boolean }[]>([]);
  const [packNote, setPackNote] = useState<string>('');

  const fields = useMemo(() => {
    const flat: Field[] = [];
    const walk = (group: Group) => {
      flat.push(...group.fields);
      (group.sections ?? []).forEach(walk);
    };
    GROUPS.forEach(walk);
    return flat;
  }, []);

  const load = useCallback(async () => {
    setNote(null);
    try {
      const response = await fetch('/api/settings', { cache: 'no-store' });
      if (!response.ok) throw new Error(`HTTP ${response.status}`);
      const body = (await response.json()) as Payload;
      setPayload(body);
      const next: Record<string, string> = {};
      for (const field of fields) next[field.path] = asDraft(at(body.layer, field.path));
      setDraft(next);
      setApiKey('');
      if (Object.keys(body.layer ?? {}).length === 0) {
        setNote({ ok: true, text: '设置文件是空的，下面显示的是默认值' });
      }
    } catch (e) {
      setPayload(null);
      setNote({ ok: false, text: `读不到设置：${e instanceof Error ? e.message : String(e)}` });
    }
  }, [fields]);

  const loadPacks = useCallback(async () => {
    try {
      const response = await fetch('/api/installed', { cache: 'no-store' });
      if (!response.ok) throw new Error(`HTTP ${response.status}`);
      const body = (await response.json()) as { name: string; version?: string; enabled?: boolean }[];
      setPacks(Array.isArray(body) ? body : []);
      setPackNote('');
    } catch (e) {
      setPackNote(`读不到包列表：${e instanceof Error ? e.message : String(e)}`);
    }
  }, []);

  const togglePack = async (name: string, enabled: boolean) => {
    // 先乐观地翻上去：这一步只是写一个标记文件，失败的概率很低，而等一轮
    // 快照再回来会让开关看起来卡住。
    setPacks((list) => list.map((one) => (one.name === name ? { ...one, enabled } : one)));
    try {
      const response = await fetch('/api/packs/toggle', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ name, enabled }),
      });
      if (!response.ok) throw new Error(`HTTP ${response.status}`);
      setPackNote(enabled ? `已启用 ${name}` : `已停用 ${name}`);
      window.setTimeout(() => { void loadPacks(); }, 700);
    } catch (e) {
      setPackNote(`切换失败：${e instanceof Error ? e.message : String(e)}`);
      void loadPacks();
    }
  };

  useEffect(() => {
    if (open) {
      void load();
      void loadPacks();
    }
  }, [open, load, loadPacks]);

  const changed = useMemo(() => {
    const list: string[] = [];
    for (const field of fields) {
      if (field.path === 'api_key') continue;
      if ((draft[field.path] ?? '') !== asDraft(at(payload?.layer, field.path))) list.push(field.path);
    }
    if (apiKey.trim() !== '') list.push('api_key');
    return list;
  }, [draft, payload, fields, apiKey]);

  const save = async () => {
    setBusy(true);
    setNote(null);
    try {
      const patch: Record<string, Json> = {};
      for (const field of fields) {
        if (field.path === 'api_key') continue;
        const raw = draft[field.path] ?? '';
        if (raw === asDraft(at(payload?.layer, field.path))) continue;
        const value = parseDraft(field, raw);
        if (value === undefined) {
          // 清空一个数值/文本 = 回到默认：删掉这一项，而不是写空字符串。
          patch[field.path] = null;
        } else {
          patch[field.path] = value;
        }
      }
      if (apiKey.trim() !== '') patch.api_key = apiKey.trim();
      if (Object.keys(patch).length === 0) {
        setNote({ ok: true, text: '没有改动' });
        return;
      }

      const response = await fetch('/api/settings', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify(patch),
      });
      const body = (await response.json().catch(() => ({}))) as { error?: string };
      if (!response.ok) throw new Error(body.error ?? `HTTP ${response.status}`);
      applyTheme(theme);
      setNote({ ok: true, text: `已保存 ${Object.keys(patch).length} 项，下一轮对话生效` });
      setApiKey('');
      window.setTimeout(() => { void load(); }, 700);
    } catch (e) {
      setNote({ ok: false, text: e instanceof Error ? e.message : String(e) });
    } finally {
      setBusy(false);
    }
  };

  const renderField = (field: Field): ReactNode => {
    const value = draft[field.path] ?? '';
    const fallback = asDraft(at(payload?.defaults, field.path));
    const isKey = field.kind === 'password';
    return (
      <label key={field.path} style={S.row}>
        <span style={S.labelRow}>
          <span style={S.label}>{field.label}</span>
          {fallback !== '' && <span style={S.default}>默认 {fallback}</span>}
        </span>

        {field.kind === 'bool' ? (
          <select
            style={S.input}
            value={value === '' ? 'false' : value}
            onChange={(e) => setDraft({ ...draft, [field.path]: e.target.value })}
          >
            <option value="true">开</option>
            <option value="false">关</option>
          </select>
        ) : field.options ? (
          <span style={S.chips}>
            {field.options.filter((one) => one !== '').map((one) => (
              <button
                key={one}
                type="button"
                style={value === one ? { ...S.chip, ...S.chipOn } : S.chip}
                onClick={() => setDraft({ ...draft, [field.path]: one })}
              >
                {one}
              </button>
            ))}
            <button type="button" style={value === '' ? { ...S.chip, ...S.chipOn } : S.chip}
              onClick={() => setDraft({ ...draft, [field.path]: '' })}>
              默认
            </button>
          </span>
        ) : (
          <input
            style={S.input}
            type={field.kind === 'number' ? 'number' : isKey ? 'password' : 'text'}
            value={field.path === 'api_key' ? apiKey : value}
            placeholder={
              field.path === 'api_key'
                ? (payload?.has_api_key ? `已设置（${payload.api_key_hint ?? '已配置'}），留空不改` : '还没设置')
                : (field.hint ?? fallback)
            }
            onChange={(e) => {
              if (field.path === 'api_key') setApiKey(e.target.value);
              else setDraft({ ...draft, [field.path]: e.target.value });
            }}
          />
        )}
        {field.hint && !field.options && field.kind !== 'bool' && field.path !== 'api_key' && (
          <span style={S.hint}>{field.hint}</span>
        )}
      </label>
    );
  };

  const countIn = (group: Group): number => {
    const own = group.fields.filter((f) => changed.includes(f.path)).length;
    const sub = (group.sections ?? []).reduce((sum, one) => sum + countIn(one), 0);
    return own + sub;
  };

  const renderGroup = (group: Group): ReactNode => (
    <Fold key={group.title} title={group.title} hint={group.hint} count={countIn(group)}>
      {group.fields.map(renderField)}
      {(group.sections ?? []).map((sub) => (
        <Fold key={`${group.title}/${sub.title}`} title={sub.title} hint={sub.hint} depth={1} count={countIn(sub)}>
          {sub.fields.map(renderField)}
        </Fold>
      ))}
    </Fold>
  );

  if (!open) return null;

  return (
    <div style={S.mask} role="dialog" aria-modal="true" aria-label="设置"
      onMouseDown={(e) => { if (e.target === e.currentTarget) onClose(); }}>
      <div style={S.panel}>
        <div style={S.head}>
          <strong style={{ fontSize: 14 }}>设置</strong>
          <span style={S.headNote}>{changed.length > 0 ? `${changed.length} 项待保存` : '没有改动'}</span>
          <button type="button" style={S.close} onClick={onClose}>关闭</button>
        </div>

        <div style={S.body}>
          {GROUPS.map(renderGroup)}

          <Fold title="主题" hint="只影响这台机器上的界面">
            <span style={S.chips}>
              {([['system', '跟随系统'], ['light', '浅色'], ['dark', '深色']] as [Choice, string][]).map(([value, label]) => (
                <button key={value} type="button"
                  style={theme === value ? { ...S.chip, ...S.chipOn } : S.chip}
                  onClick={() => { setTheme(value); applyTheme(value); }}>
                  {label}
                </button>
              ))}
            </span>
          </Fold>

          <Fold title="包" hint={`${packs.filter((p) => p.enabled).length} / ${packs.length} 启用`}>
            <div style={S.packList}>
              {packs.length === 0 && <div style={S.file}>{packNote || '（没有装的包）'}</div>}
              {packs.map((one) => (
                <label key={one.name} style={S.packRow}>
                  <input
                    type="checkbox"
                    checked={one.enabled === true}
                    onChange={(e) => { void togglePack(one.name, e.target.checked); }}
                  />
                  <span style={S.packName}>{one.name}</span>
                  {one.version && <span style={S.packVer}>{one.version}</span>}
                </label>
              ))}
            </div>
            {packNote && <div style={S.file}>{packNote}</div>}
          </Fold>

          <Fold title="诊断" hint="只读">
            <div style={S.file}>设置文件：{payload?.file ?? '（未知）'}</div>
            <div style={S.file}>
              密钥：{payload?.has_api_key ? `已设置（${payload.api_key_hint ?? '已配置'}）` : '还没设置'}
            </div>
            <div style={S.file}>
              没进界面的写死项：事件缓冲 2000 条、并发事件流 16 条、代理探活 300ms
              —— 它们要改宿主，暂时由代码决定。
            </div>
            {payload?.last_apply && (
              <div style={payload.last_apply.error ? S.bad : S.file}>
                上次保存：写入 {payload.last_apply.wrote ?? 0} 项
                {payload.last_apply.error ? `，被拒：${payload.last_apply.error}` : ''}
              </div>
            )}
          </Fold>

          {note && <div style={note.ok ? S.ok : S.bad}>{note.text}</div>}
        </div>

        <div style={S.foot}>
          <button type="button" style={S.ghost} onClick={() => { void load(); }}>重新读</button>
          <button type="button" disabled={busy}
            style={busy ? { ...S.primary, opacity: 0.6 } : S.primary}
            onClick={() => { void save(); }}>
            {busy ? '保存中…' : `保存${changed.length > 0 ? `（${changed.length}）` : ''}`}
          </button>
        </div>
      </div>
    </div>
  );
}

const S: Record<string, CSSProperties> = {
  mask: { position: 'fixed', inset: 0, background: 'rgba(0,0,0,0.35)', display: 'flex', alignItems: 'center', justifyContent: 'center', zIndex: 30 },
  panel: {
    width: 'min(720px, 94vw)', maxHeight: '88vh', display: 'flex', flexDirection: 'column',
    background: 'var(--bg,#fff)', color: 'var(--fg,#1a1c1f)',
    border: '1px solid var(--border,#e3e6ea)', borderRadius: 14, overflow: 'hidden',
    boxShadow: '0 18px 50px rgba(0,0,0,0.22)',
  },
  head: { display: 'flex', alignItems: 'center', gap: 10, padding: '12px 16px', borderBottom: '1px solid var(--border,#e3e6ea)' },
  headNote: { flex: 1, fontSize: 11, color: 'var(--muted,#6b7280)' },
  close: { border: 0, background: 'transparent', color: 'var(--muted,#6b7280)', cursor: 'pointer', fontSize: 12 },
  body: { padding: '8px 14px 14px', overflow: 'auto', display: 'flex', flexDirection: 'column', gap: 8 },
  group: {
    border: '1px solid var(--border,#e3e6ea)', borderRadius: 12, overflow: 'hidden',
    background: 'var(--panel,#f7f8fa)',
  },
  subgroup: { marginTop: 6, borderTop: '1px dashed var(--border,#e3e6ea)' },
  groupHead: {
    width: '100%', display: 'flex', alignItems: 'center', gap: 8, padding: '10px 12px',
    background: 'transparent', border: 0, cursor: 'pointer', color: 'inherit', textAlign: 'left',
  },
  chevron: { fontSize: 10, color: 'var(--muted,#6b7280)', transition: 'transform 120ms' },
  groupTitle: { fontSize: 13, fontWeight: 600 },
  subTitle: { fontSize: 12, fontWeight: 600, color: 'var(--fg,#1a1c1f)' },
  groupHint: { flex: 1, fontSize: 11, color: 'var(--muted,#6b7280)' },
  badge: { fontSize: 10, padding: '1px 6px', borderRadius: 999, background: 'var(--accent-soft,#eef2ff)', color: 'var(--accent,#2f6feb)' },
  groupBody: {
    padding: '2px 12px 12px', display: 'flex', flexDirection: 'column', gap: 12,
    background: 'var(--bg,#fff)', borderTop: '1px solid var(--border,#e3e6ea)',
  },
  subBody: { padding: '6px 10px 8px', display: 'flex', flexDirection: 'column', gap: 10 },
  row: { display: 'flex', flexDirection: 'column', gap: 3 },
  labelRow: { display: 'flex', alignItems: 'baseline', gap: 8 },
  label: { fontSize: 12, color: 'var(--muted,#6b7280)' },
  default: { fontSize: 10, color: 'var(--muted,#6b7280)', opacity: 0.75 },
  hint: { fontSize: 10, color: 'var(--muted,#6b7280)', opacity: 0.85 },
  input: {
    padding: '6px 9px', fontSize: 13, borderRadius: 8,
    border: '1px solid var(--border,#e3e6ea)', background: 'var(--bg,#fff)', color: 'inherit',
    outline: 'none', transition: 'border-color .12s, box-shadow .12s',
  },
  chips: { display: 'flex', flexWrap: 'wrap', gap: 6, marginTop: 2 },
  chip: { padding: '3px 8px', fontSize: 11, borderRadius: 999, cursor: 'pointer', border: '1px solid var(--border,#e3e6ea)', background: 'transparent', color: 'var(--muted,#6b7280)' },
  chipOn: { background: 'var(--accent-soft,#eef2ff)', color: 'var(--accent,#2f6feb)', borderColor: 'var(--accent,#2f6feb)' },
  file: { fontSize: 11, color: 'var(--muted,#6b7280)', wordBreak: 'break-all', paddingTop: 4 },
  packList: { display: 'flex', flexDirection: 'column', gap: 2, maxHeight: 260, overflow: 'auto' },
  packRow: { display: 'flex', alignItems: 'center', gap: 8, padding: '4px 6px', borderRadius: 8, fontSize: 12.5, cursor: 'pointer' },
  packName: { flex: '1 1 auto', minWidth: 0, overflow: 'hidden', textOverflow: 'ellipsis', whiteSpace: 'nowrap' },
  packVer: { flex: 'none', fontSize: 11, color: 'var(--muted,#6b7280)', fontVariantNumeric: 'tabular-nums' },
  ok: { fontSize: 12, color: 'var(--accent,#2f6feb)' },
  bad: { fontSize: 12, color: '#d33a3a' },
  foot: { display: 'flex', justifyContent: 'flex-end', gap: 8, padding: '12px 16px', borderTop: '1px solid var(--border,#e3e6ea)' },
  ghost: { padding: '7px 14px', fontSize: 12, borderRadius: 8, cursor: 'pointer', border: '1px solid var(--border,#e3e6ea)', background: 'transparent', color: 'inherit' },
  primary: { padding: '7px 16px', fontSize: 12, borderRadius: 8, cursor: 'pointer', border: 0, background: 'var(--accent,#2f6feb)', color: '#fff' },
};

export default Settings;
