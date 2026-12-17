import { base } from '../services/api'
import { useCallback, useEffect, useMemo, useRef, useState } from 'react';
import type { CSSProperties, ReactNode } from 'react';
import { apply as applyTheme, current as currentTheme } from '../app/theme';
import { Slot } from './Slot';
import { labelsOf, subscribe as onSlot } from '../services/slots';
import type { Choice } from '../app/theme';

// 设置：两栏模态（左边分区导航 + 右边内容列）。
//
// # 为什么不是手风琴
//
// 上一版是一堆可折叠分组。折叠的意思是"你得先点开才知道里面有什么"，而设置页的
// 第一诉求恰恰是"一眼看全、直奔某一项"。所以换成本地其他 agent 都用的形状：
// 左边一列分区（一屏看完），右边只显示当前分区，不折叠。
//
// # 三条约定
//
// 1. api_key 只显示有没有：后端发的是一句掩码，真值永不进浏览器。
// 2. 显示的是 settings.json 那一层，不是合并后的值 —— 合并结果混着包层和命令行层，
//    照着它显示会让人"改完发现没生效"。
// 3. 只提交改动过的键：整份提交会把界面上没显示的键一起抹掉。

type Json = null | boolean | number | string | Json[] | { [key: string]: Json };
type Layer = { [key: string]: Json };

interface Payload {
  layer?: Layer
  defaults?: Layer
  file?: string
  has_api_key?: boolean
  api_key_hint?: string
  /** 搜索密钥（Tavily 等）：同样只报有没有，真值不进浏览器。 */
  has_search_key?: boolean
  search_key_hint?: string
  /** 真实用过的模型（后端从最近会话里扫出来的），不是写死的清单。 */
  model_options?: string[]
  /** 当前路由：provider / model / api / base_url */
  route_now?: { provider?: string; model?: string; api?: string; base_url?: string; key_from?: string }
  /** /models 拉回来并缓存的模型清单 */
  model_catalog?: { id: string; name?: string; context?: number; endpoints?: string[] }[]
  /** 已知供应商（key 只报有没有） */
  providers?: { id: string; name?: string; api?: string; base_url?: string; has_key?: boolean; models?: number; active?: boolean; legacy?: boolean; custom?: boolean }[]
  last_apply?: { wrote?: number; error?: string | null; models?: string | null; credential?: string | null }
}

type Kind = 'text' | 'password' | 'number' | 'select' | 'bool';

interface Field {
  path: string
  label: string
  kind?: Kind
  hint?: string
  options?: string[]
}

interface Section {
  id: string
  label: string
  about?: string
  fields?: Field[]
}

const SECTIONS: Section[] = [
  {
    id: 'models',
    label: '模型与接口',
    about: '用哪个模型、连哪里、凭据是什么。改完下一轮对话就生效。',
    fields: [
      { path: 'model', label: '模型', hint: '厂商/型号，随便写；下面是从你最近会话里找到的候选' },
      { path: 'base_url', label: '接口地址', hint: '留空用厂商默认地址' },
      { path: 'api_key', label: 'API Key', kind: 'password', hint: '真值不进浏览器；留空表示不改' },
      { path: 'api', label: '接口协议', hint: '留空 = 按模型名与厂商推断',
        options: ['openai-completions', 'openai-responses', 'anthropic-messages', 'google-generative'] },
      { path: 'reasoning_effort', label: '推理强度', hint: '留空 = 不指定；常见 low / medium / high，也可以写别的' , options: ['low', 'medium', 'high'] },
      { path: 'delivery', label: '流式方式', hint: '留空 = 默认；常见 buffered / stream', options: ['buffered', 'stream'] },
    ],
  },
  {
    id: 'image',
    label: '读图',
    about: 'read_image 工具：大图先自动压成 JPEG 再交给模型（默认开）。',
    fields: [
      { path: 'image_auto_compress', label: '自动压缩', kind: 'bool' },
      { path: 'image_compress_over_kb', label: '超过多少 KB 才压', kind: 'number' },
      { path: 'image_max_side', label: '压缩后长边上限', kind: 'number' },
      { path: 'image_jpeg_quality', label: 'JPEG 质量', kind: 'number' },
    ],
  },
  {
    id: 'net',
    label: '连接',
    about: '代理、超时、重试。走代理时填 http://127.0.0.1:端口。',
    fields: [
      { path: 'proxy', label: '代理', hint: '留空直连' },
      { path: 'stream_idle_secs', label: '流空闲超时', kind: 'number', hint: '秒；多久没数据算断线' },
      { path: 'network.requestTimeoutSecs', label: '请求总超时', kind: 'number', hint: '秒' },
      { path: 'network.retryAttempts', label: '重试次数', kind: 'number' },
      { path: 'network.retryBackoffMs', label: '重试退避', kind: 'number', hint: '毫秒' },
    ],
  },
  {
    id: 'context',
    label: '上下文与压缩',
    about: '压缩会改写历史：阈值调低会更早动手，调高则更晚。',
    fields: [
      { path: 'context_window', label: '上下文窗口', kind: 'number', hint: 'token' },
      { path: 'max_output_tokens', label: '最大输出', kind: 'number', hint: 'token' },
      { path: 'fallback_context_window', label: '未知模型的窗口', kind: 'number', hint: '查不到模型时用它' },
      { path: 'compact_percent', label: '压缩阈值', kind: 'number', hint: '占窗口的百分比' },
      { path: 'compact_keep_recent', label: '原样保留条数', kind: 'number' },
      { path: 'compact_keep_tokens', label: '保留预算', kind: 'number', hint: 'token；0 = 按窗口 35%' },
      { path: 'compact_min_summarize', label: '最少压几条', kind: 'number' },
      { path: 'compact_chunk_tokens', label: '摘要分段阈值', kind: 'number', hint: '超过就分段做' },
      { path: 'compact_max_facts', label: '逐字事实条数', kind: 'number' },
      { path: 'estimate_ascii_per_token', label: '几个 ASCII 字符算 1 token', kind: 'number' },
      { path: 'estimate_per_message', label: '每条消息的固定开销', kind: 'number' },
    ],
  },
  {
    id: 'tools',
    label: '工具与回合',
    about: '一轮最多几步、工具跑多久、过大的回显怎么剪。',
    fields: [
      { path: 'max_steps', label: '单回合最多几步', kind: 'number' },
      { path: 'tool_timeout_secs', label: '工具超时', kind: 'number', hint: '秒' },
      { path: 'tool_output.enabled', label: '剪枝过大的工具输出', kind: 'bool' },
      { path: 'tool_output.head_chars', label: '保留头部字符', kind: 'number' },
      { path: 'tool_output.tail_chars', label: '保留尾部字符', kind: 'number' },
      { path: 'tool_output.keep_recent', label: '最近几条不剪', kind: 'number' },
      { path: 'tool_output.keep_images', label: '保留几张图', kind: 'number' },
    ],
  },
  {
    id: 'subagent',
    label: '子代理',
    about: 'delegate 派出去的那个进程跑多久、能嵌几层。',
    fields: [
      // 只留真的接上了代码的那一个。
      //
      // 这里原来还有"最多几步 / 最长运行 / 最大嵌套深度"—— 那三个值**没有任何代码读**
      // （delegate 是异步派一个独立进程、根本不等它），摆在这里就是假开关。
      // 宁可少一个开关，也不要一个改了没反应的。
      { path: 'delegate_cli', label: '用的内核程序', hint: '留空用当前这份' },
    ],
  },
  {
    id: 'external',
    label: '外部服务',
    about: 'MCP、插件、下载、搜索。',
    fields: [
      { path: 'mcp_timeout_secs', label: 'MCP 超时', kind: 'number', hint: '秒' },

      { path: 'download_timeout_secs', label: '下载超时', kind: 'number', hint: '秒' },
      { path: 'pack_copy_timeout_secs', label: '装包拷贝超时', kind: 'number', hint: '秒' },
      { path: 'search.provider', label: '搜索提供方' },
      { path: 'search.apiKey', label: '搜索密钥', kind: 'password' },
      { path: 'search.maxResults', label: '最多结果数', kind: 'number' },
    ],
  },
  {
    id: 'session',
    label: '会话与界面',
    about: '侧栏列几条、打开会话时加载多少。',
    fields: [
      { path: 'session_list_count', label: '侧栏列几条', kind: 'number' },
      { path: 'session_open_radius', label: '打开会话时前后取几条', kind: 'number' },
    ],
  },
  { id: 'packs', label: '包', about: '装着的包，勾上就是启用。改完下一轮对话生效。' },
  { id: 'theme', label: '主题', about: '只影响这台机器上的界面，不进内核。' },
  { id: 'about', label: '诊断', about: '这一份是哪次构建、设置文件在哪。只读。' },
];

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

/** 一行设置：左边标签与说明，右边控件。 */
function Row({ label, hint, extra, children }: {
  label: string;
  hint?: string;
  extra?: ReactNode;
  children: ReactNode;
}) {
  return (
    <div className="ngu-set-row" style={S.row}>
      <div style={S.rowLabel}>
        <div style={S.rowTitle}>
          {label}
          {extra}
        </div>
        {hint && <div style={S.rowHint}>{hint}</div>}
      </div>
      <div className="ngu-set-row-control" style={S.rowControl}>{children}</div>
    </div>
  );
}

export function Settings({ open, onClose, session = '' }: { open: boolean; onClose: () => void; session?: string }) {
  const [active, setActive] = useState<string>(SECTIONS[0].id);
  const [payload, setPayload] = useState<Payload | null>(null);
  const [draft, setDraft] = useState<Record<string, string>>({});
  const [apiKey, setApiKey] = useState('');
  // 搜索密钥：和 api_key 同一套规矩 —— 真值不进浏览器，留空表示不改。
  const [searchKey, setSearchKey] = useState('');
  const [theme, setTheme] = useState<Choice>(currentTheme());
  const [note, setNote] = useState<{ ok: boolean; text: string } | null>(null);
  const [busy, setBusy] = useState(false);
  const [packs, setPacks] = useState<{ name: string; version?: string; enabled?: boolean }[]>([]);
  const [packNote, setPackNote] = useState('');
  // 包注册的设置分区（settings.section）。壳按注册顺序给每个带 label 的注册
  // 生成一个导航项 —— 这样"包里能配的东西"不必长在设置页的某一个角落里。
  const [packSections, setPackSections] = useState<string[]>(() => labelsOf('settings.section'));
  const closeRef = useRef<HTMLButtonElement | null>(null);
  // 这次保存写给谁：全局，还是"只对这个对话"。
  //
  // 每个对话可以有自己的 API / 模型 —— 但那必须是**显式选的**，不能靠猜：
  // 在全局页改的东西会改到所有人。
  const [scope, setScope] = useState<'global' | 'session'>('global');
  // 每个接口行上「要存的 key」的草稿（只写，不回显）。
  const [keys, setKeys] = useState<Record<string, string>>({});
  // 内置预设只是目录（9 家都在里面但没有 key，用不了）——默认收起，别占地方。
  const [showPresets, setShowPresets] = useState(false);
  // 「新增接口」小表单：自己的一套网关（base_url + 协议 + key）。
  const [adding, setAdding] = useState(false);
  const [newProv, setNewProv] = useState({ id: '', base_url: '', api: 'openai-completions', key: '' });

  const fields = useMemo(() => SECTIONS.flatMap((one) => one.fields ?? []), []);

  const load = useCallback(async () => {
    setNote(null);
    try {
      const response = await fetch(base() + '/api/settings', { cache: 'no-store' });
      if (!response.ok) throw new Error(`HTTP ${response.status}`);
      const body = (await response.json()) as Payload;
      setPayload(body);
      const next: Record<string, string> = {};
      for (const field of fields) next[field.path] = asDraft(at(body.layer, field.path));
      setDraft(next);
      setApiKey('');
      setSearchKey('');
    } catch (e) {
      setPayload(null);
      setNote({ ok: false, text: `读不到设置：${e instanceof Error ? e.message : String(e)}` });
    }
  }, [fields]);

  const loadPacks = useCallback(async () => {
    try {
      const response = await fetch(base() + '/api/installed', { cache: 'no-store' });
      if (!response.ok) throw new Error(`HTTP ${response.status}`);
      const body = (await response.json()) as { name: string; version?: string; enabled?: boolean }[];
      setPacks(Array.isArray(body) ? body : []);
      setPackNote('');
    } catch (e) {
      setPackNote(`读不到包列表：${e instanceof Error ? e.message : String(e)}`);
    }
  }, []);

  useEffect(() => onSlot((name) => {
    if (name === 'settings.section') setPackSections(labelsOf('settings.section', session));
  }), []);

  useEffect(() => {
    if (!open) return;
    void load();
    void loadPacks();
    // 打开就把焦点放到关闭键：键盘用户不该先在弹窗里找出口。
    window.setTimeout(() => closeRef.current?.focus(), 30);
  }, [open, load, loadPacks]);

  useEffect(() => {
    if (!open) return;
    const onKey = (event: KeyboardEvent) => { if (event.key === 'Escape') onClose(); };
    document.addEventListener('keydown', onKey);
    return () => document.removeEventListener('keydown', onKey);
  }, [open, onClose]);

  const changed = useMemo(() => {
    const list: string[] = [];
    for (const field of fields) {
      if (field.path === 'api_key') continue;
      if ((draft[field.path] ?? '') !== asDraft(at(payload?.layer, field.path))) list.push(field.path);
    }
    if (apiKey.trim() !== '') list.push('api_key');
    if (searchKey.trim() !== '') list.push('search.apiKey');
    return list;
  }, [draft, payload, fields, apiKey]);

  const changedIn = (section: Section): number =>
    (section.fields ?? []).filter((field) => changed.includes(field.path)).length;

  const save = async () => {
    setBusy(true);
    setNote(null);
    try {
      const patch: Record<string, Json> = {};
      for (const field of fields) {
        if (field.path === 'api_key') continue;
        const raw = draft[field.path] ?? '';
        if (raw === asDraft(at(payload?.layer, field.path))) continue;
        if (raw === '') { patch[field.path] = null; continue; }
        if (field.kind === 'number') {
          const number = Number(raw);
          if (!Number.isFinite(number)) throw new Error(`${field.label} 不是数字`);
          patch[field.path] = number;
        } else if (raw === 'true' || raw === 'false') {
          patch[field.path] = raw === 'true';
        } else {
          patch[field.path] = raw;
        }
      }
      if (apiKey.trim() !== '') patch.api_key = apiKey.trim();
      if (searchKey.trim() !== '') patch['search.apiKey'] = searchKey.trim();
      if (Object.keys(patch).length === 0) { setNote({ ok: true, text: '没有改动' }); return; }

      // 选"仅本对话"时，包成作用域信封：后端只写 sessions/<id>/settings.json，
    // 不碰全局那份。
      const outgoing: unknown = scope === 'session'
        ? { scope: { kind: 'session', session }, patch }
        : patch;
      const response = await fetch(base() + '/api/settings', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify(outgoing),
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

  const togglePack = async (name: string, enabled: boolean) => {
    setPacks((list) => list.map((one) => (one.name === name ? { ...one, enabled } : one)));
    try {
      const response = await fetch(base() + '/api/packs/toggle', {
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

  const renderControl = (field: Field): ReactNode => {
    const value = field.path === 'api_key' ? apiKey : (draft[field.path] ?? '');
    const fallback = asDraft(at(payload?.defaults, field.path));
    const set = (next: string) => {
      if (field.path === 'api_key') setApiKey(next);
      else setDraft({ ...draft, [field.path]: next });
    };

    // 布尔只有两种取值，用两个按钮最清楚；其余**一律自由输入**。
    //
    // 之前把模型、推理强度、流式方式做成固定的几个按钮 —— 等于把配置文件能写的
    // 东西在界面上限死了：换个模型就得等壳改代码。现在它们是普通输入框，
    // 已知取值只作为建议（datalist），打什么都行。
    if (field.kind === 'bool') {
      return (
        <div style={S.chips}>
          {['true', 'false'].map((one) => (
            <button
              key={one}
              type="button"
              style={value === one ? { ...S.chip, ...S.chipOn } : S.chip}
              onClick={() => set(one)}
            >
              {one === 'true' ? '开' : '关'}
            </button>
          ))}
          <button type="button" style={value === '' ? { ...S.chip, ...S.chipOn } : S.chip} onClick={() => set('')}>
            默认
          </button>
        </div>
      );
    }

    // 建议值：模型来自真实会话，其余来自代码里认识的取值。都只是建议，不是限制。
    const listId = 'ngu-list-' + field.path.replace(/\./g, '-');
    const suggestions = field.path === 'model'
      ? (payload?.model_options ?? [])
      : (field.options ?? []);
    const secret = field.path === 'api_key' || field.path === 'search.apiKey';
    const secretValue = field.path === 'api_key' ? apiKey : searchKey;
    const secretHint = field.path === 'api_key'
      ? (payload?.has_api_key ? `已设置（${payload.api_key_hint ?? '已配置'}），留空不改` : '还没设置')
      : (payload?.has_search_key ? `已设置（${payload.search_key_hint ?? '已配置'}），留空不改` : '还没设置');
    return (
      <>
      {suggestions.length > 0 && (
        <datalist id={listId}>
          {suggestions.filter(Boolean).map((one) => (
            <option key={one} value={one} />
          ))}
        </datalist>
      )}
      <input
        list={suggestions.length > 0 ? listId : undefined}
        style={S.input}
        type={field.kind === 'number' ? 'number' : secret ? 'password' : 'text'}
        value={secret ? secretValue : value}
        placeholder={secret ? secretHint : (field.hint ?? fallback)}
        onChange={(e) => {
          if (field.path === 'api_key') setApiKey(e.target.value);
          else if (field.path === 'search.apiKey') setSearchKey(e.target.value);
          else set(e.target.value);
        }}
      />
      </>
    );
  };

  const packIndexActive = active.startsWith('pack:') ? Number(active.slice(5)) : -1;
  const packLabel = packIndexActive >= 0 ? packSections[packIndexActive] : undefined;
  const section = packIndexActive >= 0
    ? { id: active, label: packLabel ?? '包设置', about: '这个分区由包提供。' }
    : (SECTIONS.find((one) => one.id === active) ?? SECTIONS[0]);

  // 所有"写设置"的动作收进一条路：POST → 内核落盘/写凭据/重推 → 隔一拍再读一遍。
  const postSettings = async (patch: Record<string, Json>, okText: string) => {
    setBusy(true);
    setNote(null);
    try {
      const response = await fetch(base() + '/api/settings', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify(patch),
      });
      const reply = (await response.json().catch(() => ({}))) as { error?: string };
      if (!response.ok) throw new Error(reply.error ?? `HTTP ${response.status}`);
      setNote({ ok: true, text: okText });
      window.setTimeout(() => { void load(); }, 900);
      window.setTimeout(() => { void load(); }, 2200);
    } catch (e) {
      setNote({ ok: false, text: e instanceof Error ? e.message : String(e) });
    } finally {
      setBusy(false);
    }
  };

  // 刷新模型清单：不是设置键，是一次动作 —— 内核去 GET /models、写缓存、重推设置。
  const refreshModels = async () => {
    await postSettings({ refresh_models: true }, '已提交刷新，等内核拉回来…');
  };

  type ProviderRow = NonNullable<Payload['providers']>[number];

  // 「用这家」：写 route.provider + 它的 api/base_url；key 在 credentials.json 里
  // （下面「存 key」写它），平铺的 api_key 切走之后就不再顶替。
  const useProvider = (one: ProviderRow) => {
    const patch: Record<string, Json> = { 'route.provider': one.id };
    if (one.api) {
      patch['route.api'] = one.api;
      patch['providers.' + one.id + '.api'] = one.api;
    }
    if (one.base_url) patch['providers.' + one.id + '.base_url'] = one.base_url;
    void postSettings(patch, `已切换到 ${one.name ?? one.id}（下一轮生效）`);
  };

  const saveKey = (one: ProviderRow) => {
    const value = (keys[one.id] ?? '').trim();
    if (value === '') { setNote({ ok: false, text: `${one.id} 的 key 是空的` }); return; }
    void postSettings({ credential: { provider: one.id, key: value } }, `已保存 ${one.id} 的 key`);
  };

  // 新增一个自定义接口：名字 + base_url + 协议 + key（key 进 credentials.json）。
  const addProvider = () => {
    const id = newProv.id.trim();
    if (!/^[a-zA-Z0-9_-]+$/.test(id)) { setNote({ ok: false, text: '名字只能是字母、数字、_、-（例：my-gw）' }); return; }
    if (newProv.base_url.trim() === '') { setNote({ ok: false, text: 'base_url 不能空' }); return; }
    const patch: Record<string, Json> = {};
    patch['providers.' + id + '.base_url'] = newProv.base_url.trim();
    patch['providers.' + id + '.api'] = newProv.api;
    if (newProv.key.trim() !== '') patch.credential = { provider: id, key: newProv.key.trim() };
    setNewProv({ id: '', base_url: '', api: 'openai-completions', key: '' });
    setAdding(false);
    void postSettings(patch, `接口 ${id} 已保存`);
  };

  // 模型与接口分区开头那一块：当前路由 + 模型下拉 + 接口列表（可切换、可存 key）。
  const routePanel = (): ReactNode => {
    const now = payload?.route_now;
    const catalog = payload?.model_catalog ?? [];
    const providers = payload?.providers ?? [];
    const current = draft.model ?? '';
    const found = catalog.find((one) => one.id === current);
    return (
      <div>
        <Row label="当前路由" hint="这一轮实际用的 provider / 模型 / 协议">
          <span style={S.mono}>
            {now
              ? `${now.provider ?? '-'} · ${now.model ?? '（没设模型）'} · ${now.api ?? '-'}${now.base_url ? ` · ${now.base_url}` : ''}`
              : '（还没拿到）'}
          </span>
        </Row>
        <Row label="模型清单" hint={catalog.length > 0 ? `${catalog.length} 条，来自 /models（缓存）` : '还没拉过：点右边刷新'}>
          <div style={{ display: 'flex', gap: 6, alignItems: 'center', flexWrap: 'wrap' }}>
            <select
              style={S.input}
              value={catalog.some((one) => one.id === current) ? current : ''}
              onChange={(event) => { if (event.target.value !== '') setDraft({ ...draft, model: event.target.value }); }}
            >
              <option value="">{current !== '' ? `当前：${current}` : '（从清单里选）'}</option>
              {catalog.map((one) => (
                <option key={one.id} value={one.id}>
                  {one.id}{one.context ? ` · ctx ${one.context}` : ''}{(one.endpoints ?? []).length > 0 ? ` · ${(one.endpoints ?? []).join(' ')}` : ''}
                </option>
              ))}
            </select>
            <button type="button" style={S.ghost} onClick={() => { void refreshModels(); }}>刷新模型清单</button>
          </div>
        </Row>
        {found && (
          <Row label="这个模型" hint="supported_endpoints 决定它认哪些协议">
            <span style={S.mono}>
              {found.id}{found.context ? ` · ctx ${found.context}` : ''}{(found.endpoints ?? []).length > 0 ? ` · ${(found.endpoints ?? []).join(' ')}` : ''}
            </span>
          </Row>
        )}
        {providers.length > 0 && (() => {
          const visible = providers.filter((one) => showPresets || one.active === true || one.has_key === true || one.custom === true || one.legacy === true);
          return (
          <Row label="接口" hint="「用这家」切当前路由；key 存进 credentials.json（只写、不回显）。内置预设只是目录，能用的是你自己加了 key 的那些">
            <div style={{ display: 'flex', flexDirection: 'column', gap: 6 }}>
              {visible.map((one) => (
                <div key={one.id} style={{ display: 'flex', flexWrap: 'wrap', gap: 6, alignItems: 'center' }}>
                  <span style={one.active ? { ...S.mono, color: 'var(--accent, #2f6feb)', fontWeight: 600 } : S.mono}>
                    {one.active ? '● ' : ''}{one.id} · {one.api ?? '-'} · {one.base_url || '（未配地址）'} · {one.has_key ? '有 key' : '无 key'}
                  </span>
                  <button type="button" style={S.ghost} disabled={busy || one.active === true} onClick={() => useProvider(one)}>
                    {one.active === true ? '当前' : '用这家'}
                  </button>
                  <input
                    style={{ ...S.input, width: 140 }}
                    type="password"
                    placeholder={one.has_key ? '换 key（只写）' : '填 key'}
                    value={keys[one.id] ?? ''}
                    onChange={(event) => setKeys({ ...keys, [one.id]: event.target.value })}
                  />
                  <button type="button" style={S.ghost} disabled={busy} onClick={() => saveKey(one)}>存 key</button>
                </div>
              ))}
              <div style={{ display: 'flex', gap: 6, flexWrap: 'wrap', alignItems: 'center' }}>
                <button type="button" style={S.ghost} onClick={() => setShowPresets(!showPresets)}>
                  {showPresets ? '收起内置预设' : `内置预设（${providers.length - visible.length} 家，点开看）`}
                </button>
                <button type="button" style={S.ghost} onClick={() => setAdding(!adding)}>
                  {adding ? '取消' : '＋ 新增接口'}
                </button>
              </div>
              {adding && (
                <div style={{ display: 'flex', flexWrap: 'wrap', gap: 6, alignItems: 'center' }}>
                  <input style={{ ...S.input, width: 120 }} placeholder="名字（如 my-gw）" value={newProv.id} onChange={(e) => setNewProv({ ...newProv, id: e.target.value })} />
                  <input style={{ ...S.input, width: 230 }} placeholder="base_url（https://…/v1）" value={newProv.base_url} onChange={(e) => setNewProv({ ...newProv, base_url: e.target.value })} />
                  <select style={S.input} value={newProv.api} onChange={(e) => setNewProv({ ...newProv, api: e.target.value })}>
                    {['openai-completions', 'openai-responses', 'anthropic-messages', 'google-generative'].map((one) => (<option key={one} value={one}>{one}</option>))}
                  </select>
                  <input style={{ ...S.input, width: 150 }} type="password" placeholder="key（只写）" value={newProv.key} onChange={(e) => setNewProv({ ...newProv, key: e.target.value })} />
                  <button type="button" style={S.ghost} disabled={busy} onClick={() => addProvider()}>保存接口</button>
                </div>
              )}
            </div>
          </Row>
          );
        })()}
      </div>
    );
  };

  const body = (): ReactNode => {
    // 包里注册的分区：一个分区一个容器，只挂它自己那一条。
    const packIndex = active.startsWith('pack:') ? Number(active.slice(5)) : -1;
    if (packIndex >= 0) {
      return (
        <div style={S.packSection}>
          <Slot name="settings.section" only={packIndex} ctx={{ session }} />
        </div>
      );
    }

    if (section.id === 'packs') {
      return (
        <div>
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
          {packs.length === 0 && <div style={S.empty}>{packNote || '（没有装的包）'}</div>}
        </div>
      );
    }

    if (section.id === 'theme') {
      return (
        <div style={{ ...S.chips, justifyContent: 'flex-start' }}>
          {([['system', '跟随系统'], ['light', '浅色'], ['dark', '深色']] as [Choice, string][]).map(([value, label]) => (
            <button
              key={value}
              type="button"
              style={theme === value ? { ...S.chip, ...S.chipOn } : S.chip}
              onClick={() => { setTheme(value); applyTheme(value); }}
            >
              {label}
            </button>
          ))}
        </div>
      );
    }

    if (section.id === 'about') {
      return (
        <div>
          <Row label="设置文件" hint="界面显示和修改的就是这一层">
            <span style={S.mono}>{payload?.file ?? '（未知）'}</span>
          </Row>
          <Row label="API Key" hint="只报有没有，真值不进浏览器">
            <span style={S.mono}>{payload?.has_api_key ? `已设置（${payload.api_key_hint ?? '已配置'}）` : '还没设置'}</span>
          </Row>
          <Row label="上次保存">
            <span style={S.mono}>
              {payload?.last_apply
                ? `写入 ${payload.last_apply.wrote ?? 0} 项${payload.last_apply.error ? `，被拒：${payload.last_apply.error}` : ''}`
                : '还没有'}
            </span>
          </Row>
          <Row label="没进界面的写死项" hint="要改宿主，暂时由代码决定">
            <span style={S.mono}>事件缓冲 2000 条 · 并发事件流 16 · 代理探活 300ms</span>
          </Row>
        </div>
      );
    }

    return (
      <div>
        {section.id === 'models' && routePanel()}
        {(section.fields ?? []).map((field) => {
          const dirty = changed.includes(field.path);
          const fallback = asDraft(at(payload?.defaults, field.path));
          return (
            <Row
              key={field.path}
              label={field.label}
              hint={field.hint}
              extra={dirty
                ? <span style={S.dirty}>已改</span>
                : (fallback !== '' ? <span style={S.fallbackSec}>默认 {fallback}</span> : null)}
            >
              {renderControl(field)}
            </Row>
          );
        })}
      </div>
    );
  };

  if (!open) return null;

  return (
    <>
      <style>{MOBILE_CSS}</style>
    <div style={S.overlay} role="presentation">
      <div style={S.mask} aria-hidden="true" onClick={onClose} />
      <div className="ngu-set-panel" style={S.panel} role="dialog" aria-modal="true" aria-label="设置">
        <nav className="ngu-set-nav" style={S.nav}>
          <div style={S.navTitle}>设置</div>
          <div className="ngu-set-navlist" style={S.navList}>
            {SECTIONS.map((one) => {
              const count = one.id === 'packs' ? 0 : changedIn(one);
              return (
                <button
                  key={one.id}
                  type="button"
                  className="ngu-set-cell"
                  style={one.id === section.id && packIndexActive < 0 ? { ...S.navCell, ...S.navCellOn } : S.navCell}
                  aria-current={one.id === section.id && packIndexActive < 0 ? 'true' : undefined}
                  onClick={() => setActive(one.id)}
                >
                  <span style={S.navLabel}>{one.label}</span>
                  {one.id === 'packs' && <span style={S.navMeta}>{packs.filter((p) => p.enabled).length}/{packs.length}</span>}
                  {count > 0 && <span style={S.badge}>{count}</span>}
                </button>
              );
            })}
            {packSections.map((label, index) => (
              <button
                key={'pack:' + label}
                type="button"
                style={active === 'pack:' + index ? { ...S.navCell, ...S.navCellOn } : S.navCell}
                aria-current={active === 'pack:' + index ? 'true' : undefined}
                onClick={() => setActive('pack:' + index)}
              >
                <span style={S.navLabel}>{label}</span>
                <span style={S.navMeta}>包</span>
              </button>
            ))}
          </div>
        </nav>

        <div style={S.content}>
          <div style={S.header}>
            <div style={S.headText}>
              <div style={S.headTitle}>{section.label}</div>
              {section.about && <div style={S.headAbout}>{section.about}</div>}
            </div>
            {session !== '' && (
              <div style={S.scope}>
                {(['global', 'session'] as const).map((one) => (
                  <button
                    key={one}
                    type="button"
                    style={scope === one ? { ...S.chip, ...S.chipOn } : S.chip}
                    onClick={() => setScope(one)}
                    title={one === 'global' ? '改所有对话的默认值' : '只改这一个对话'}
                  >
                    {one === 'global' ? '所有对话' : '仅本对话'}
                  </button>
                ))}
              </div>
            )}
            <button ref={closeRef} type="button" style={S.close} onClick={onClose} aria-label="关闭">✕</button>
          </div>

          <div style={S.options}>
            {body()}
            {section.id === 'about' && <Slot name="settings.extra" ctx={{ session }} />}
            {note && <div style={note.ok ? S.ok : S.bad}>{note.text}</div>}
            {/* 包往设置页里加自己的分区：没有包注册时什么都不画 */}
            {section.id === 'packs' && packNote && <div style={S.ok}>{packNote}</div>}
          </div>

          <div style={S.footer}>
            <span style={S.footNote}>{changed.length > 0 ? `${changed.length} 项待保存` : '没有改动'}</span>
            <button type="button" style={S.ghost} onClick={() => { void load(); void loadPacks(); }}>重新读</button>
            <button
              type="button"
              disabled={busy || changed.length === 0}
              style={busy || changed.length === 0 ? { ...S.primary, opacity: 0.5 } : S.primary}
              onClick={() => { void save(); }}
            >
              {busy ? '保存中…' : '保存'}
            </button>
          </div>
        </div>
      </div>
    </div>
    </>
  );
}



// 窄屏（手机）下的布局。
//
// 行内样式写不了 media query，所以这一份必须是真样式表。三件事：
//   * 面板铺满可用宽度，不再固定 820 —— 390 宽的手机上 820 就是横向溢出；
//   * 分区导航从竖排变横排可滑，否则它要吃掉半屏；
//   * 字段行从"左标签 / 右控件"两列变一列，否则控件只剩几十像素。
const MOBILE_CSS = `
/* 面板高度：先给老浏览器一个 vh 版本，认得 dvh 的再用动态视口高度。
   两条都保留 —— 只有一条的话，不支持 dvh 的浏览器会用"地址栏收起后"的
   vh，把面板底部顶出屏幕，而遮罩层又滑不动。 */
.ngu-set-panel { height: min(720px, calc(100vh - 32px)); max-height: calc(100vh - 32px); }
@supports (height: 100dvh) {
  .ngu-set-panel { height: min(720px, calc(100dvh - 32px)); max-height: calc(100dvh - 32px); }
}
/* 面板内部的三段：导航（可滚）、内容区（flex:1 且能收缩）、底部固定 */
.ngu-set-panel > div { min-height: 0; }

@media (max-width: 640px) {
  .ngu-set-panel {
    flex-direction: column !important;
    width: calc(100vw - 16px) !important;
    /* min() 里混单位必须用 calc 包一下，否则整条声明被浏览器丢掉，
       面板就退回桌面的固定高度，小屏上正好把底部切掉。 */
    height: calc(100vh - 24px) !important;
    height: calc(100dvh - 24px) !important;
    max-height: calc(100dvh - 24px) !important;
    border-radius: 16px !important;
  }
  /* 手机上内容列和滚动区必须能收缩，否则又会"滑不动" */
  .ngu-set-panel > div { min-height: 0 !important; }
  .ngu-set-nav {
    width: 100% !important;
    max-height: 52px !important;
    flex-direction: row !important;
    flex-wrap: nowrap !important;
    overflow-x: auto !important;
    overflow-y: hidden !important;
    gap: 6px !important;
    padding: 10px 10px 8px !important;
    border-right: 0 !important;
    border-bottom: 1px solid var(--border, #e3e6ea) !important;
  }
  .ngu-set-nav > div:first-child { display: none; }
  /* 列表这一层也必须横排：只把外层导航改成 row 的话，列表仍按 column 排，
     10 个分区被 52px 高的容器裁掉，只剩第一个露在外面 —— 表现就是
     "只有模型与接口能用"。 */
  .ngu-set-navlist {
    flex-direction: row !important;
    flex-wrap: nowrap !important;
    gap: 6px !important;
    height: auto !important;
    min-height: 0 !important;
  }
  .ngu-set-cell {
    flex: none !important;
    width: auto !important;
    white-space: nowrap !important;
    padding: 0 12px !important;
    height: 32px !important;
  }
  .ngu-set-row {
    grid-template-columns: 1fr !important;
    gap: 6px !important;
    padding: 10px 0 !important;
  }
  .ngu-set-row-control { justify-content: flex-start !important; }
  .ngu-set-row-control input { width: 100% !important; }
}
`;

const S: Record<string, CSSProperties> = {
  overlay: {
    position: 'fixed', inset: 0, zIndex: 40,
    display: 'flex', alignItems: 'center', justifyContent: 'center',
    // 兜底：面板比视口还高时，整层可以滚 —— 否则底部（保存键）永远够不到。
    overflowY: 'auto', padding: 12, boxSizing: 'border-box',
  },
  mask: { position: 'absolute', inset: 0, background: 'rgba(0,0,0,.32)' },
  panel: {
    position: 'relative',
    display: 'flex',
    width: 'var(--shell-panel-w, 820px)',
    // 高度交给 .ngu-set-panel（样式表里 vh → dvh 两级兜底）。
    // 手机上的 100vh 是"地址栏收起后"的高度，比可见区高；写死在行内会把
    // 面板底部连保存键一起顶出屏幕，而遮罩层又滑不动 —— 就是"设置不能滑动"。
    maxWidth: 'calc(100vw - 24px)',
    borderRadius: 'var(--radius-lg, 20px)',
    overflow: 'hidden',
    background: 'var(--bg, #fff)',
    color: 'var(--fg, #1a1c1f)',
    border: '1px solid var(--border, #e3e6ea)',
    boxShadow: '0 24px 64px rgba(0,0,0,.28)',
  },
  nav: {
    flex: 'none',
    minHeight: 0,
    overflowY: 'auto',
    width: 'var(--shell-nav-w, 196px)',
    display: 'flex',
    flexDirection: 'column',
    gap: 14,
    padding: '20px 12px 12px',
    boxSizing: 'border-box',
    background: 'var(--panel, #f7f8fa)',
    borderRight: '1px solid var(--border, #e3e6ea)',
  },
  navTitle: { padding: '0 10px', fontSize: 15, fontWeight: 600 },
  navList: { display: 'flex', flexDirection: 'column', gap: 2 },
  navCell: {
    display: 'flex',
    alignItems: 'center',
    gap: 8,
    height: 36,
    padding: '0 10px',
    border: 0,
    borderRadius: 'var(--radius-md, 12px)',
    background: 'transparent',
    color: 'var(--fg, #1a1c1f)',
    font: 'inherit',
    fontSize: 13.5,
    textAlign: 'left',
    cursor: 'pointer',
  },
  navCellOn: { background: 'var(--active, rgba(47,111,235,.12))', fontWeight: 600 },
  navLabel: { flex: '1 1 auto', minWidth: 0, overflow: 'hidden', textOverflow: 'ellipsis', whiteSpace: 'nowrap' },
  navMeta: { flex: 'none', fontSize: 11, color: 'var(--muted, #6b7280)' },
  badge: {
    flex: 'none', minWidth: 18, textAlign: 'center', fontSize: 10.5, padding: '1px 5px',
    borderRadius: 999, background: 'var(--accent, #2f6feb)', color: 'var(--bg, #fff)',
  },
  // minHeight: 0 是关键：flex 子项默认 min-height:auto，内容一多就不肯收缩，
  // 面板 overflow:hidden 会把下半截（含保存键）直接切掉 —— 表现为"滑不动"。
  content: { flex: 1, minWidth: 0, minHeight: 0, display: 'flex', flexDirection: 'column' },
  header: { flex: 'none', display: 'flex', alignItems: 'flex-start', gap: 12, padding: '18px 18px 12px' },
  headText: { flex: 1, minWidth: 0 },
  headTitle: { fontSize: 15, fontWeight: 600 },
  headAbout: { marginTop: 2, fontSize: 12, lineHeight: 1.6, color: 'var(--muted, #6b7280)' },
  scope: { display: 'flex', gap: 6, alignItems: 'center' },
  close: {
    flex: 'none', width: 28, height: 28, border: 0, borderRadius: 8, cursor: 'pointer',
    background: 'transparent', color: 'var(--muted, #6b7280)', fontSize: 13,
  },
  options: {
    flex: 1, minHeight: 0, overflowY: 'auto', overflowX: 'hidden',
    overscrollBehavior: 'contain', WebkitOverflowScrolling: 'touch',
    padding: '0 18px 18px',
  },
  row: {
    display: 'grid',
    gridTemplateColumns: 'minmax(0, 1fr) minmax(0, 260px)',
    gap: 16,
    alignItems: 'center',
    padding: '10px 0',
    borderBottom: '1px solid var(--border, #e3e6ea)',
  },
  rowLabel: { minWidth: 0 },
  rowTitle: { display: 'flex', alignItems: 'center', gap: 6, fontSize: 13 },
  rowHint: { marginTop: 2, fontSize: 11.5, lineHeight: 1.5, color: 'var(--muted, #6b7280)' },
  rowControl: { minWidth: 0, display: 'flex', justifyContent: 'flex-end' },
  dirty: {
    fontSize: 10, padding: '1px 6px', borderRadius: 999,
    background: 'var(--accent, #2f6feb)', color: 'var(--bg, #fff)',
  },
  fallbackSec: { fontSize: 10.5, color: 'var(--muted, #6b7280)', opacity: 0.75 },
  input: {
    width: '100%', boxSizing: 'border-box',
    padding: '7px 10px', fontSize: 13, borderRadius: 9, outline: 'none',
    border: '1px solid var(--border, #e3e6ea)', background: 'var(--bg, #fff)', color: 'inherit',
  },
  chips: { display: 'flex', flexWrap: 'wrap', gap: 6, justifyContent: 'flex-end' },
  chip: {
    padding: '4px 10px', fontSize: 12, borderRadius: 999, cursor: 'pointer',
    border: '1px solid var(--border, #e3e6ea)', background: 'transparent', color: 'var(--muted, #6b7280)',
  },
  chipOn: {
    background: 'var(--active, rgba(47,111,235,.12))',
    color: 'var(--accent, #2f6feb)',
    borderColor: 'var(--accent, #2f6feb)',
  },
  packRow: {
    display: 'flex', alignItems: 'center', gap: 10, padding: '8px 2px',
    borderBottom: '1px solid var(--border, #e3e6ea)', fontSize: 13, cursor: 'pointer',
  },
  packName: { flex: '1 1 auto', minWidth: 0, overflow: 'hidden', textOverflow: 'ellipsis', whiteSpace: 'nowrap' },
  packVer: { flex: 'none', fontSize: 11.5, color: 'var(--muted, #6b7280)', fontVariantNumeric: 'tabular-nums' },
  empty: { padding: '12px 2px', fontSize: 12.5, color: 'var(--muted, #6b7280)' },
  mono: { fontSize: 12, color: 'var(--muted, #6b7280)', wordBreak: 'break-all', textAlign: 'right' },
  packSection: { paddingTop: 4 },
  footer: {
    flex: 'none', display: 'flex', alignItems: 'center', gap: 8,
    padding: '12px 18px', borderTop: '1px solid var(--border, #e3e6ea)',
  },
  footNote: { flex: 1, fontSize: 11.5, color: 'var(--muted, #6b7280)' },
  ok: { marginTop: 10, fontSize: 12, color: 'var(--accent, #2f6feb)' },
  bad: { marginTop: 10, fontSize: 12, color: 'var(--danger, #d33a3a)' },
  ghost: {
    padding: '7px 14px', fontSize: 12.5, borderRadius: 9, cursor: 'pointer',
    border: '1px solid var(--border, #e3e6ea)', background: 'transparent', color: 'inherit',
  },
  primary: {
    padding: '7px 16px', fontSize: 12.5, borderRadius: 9, cursor: 'pointer', border: 0,
    background: 'var(--accent, #2f6feb)', color: 'var(--bg, #fff)',
  },
};

export default Settings;
