// 事件 → 界面状态。纯函数：旧 state 一律不碰，每次都给出新对象。
// App 的 useReducer 靠引用比较决定要不要重绘，原地改一处等于让界面停在上一帧。

import type { ChatMessage, ChatState, Ev, ToolCall, Usage } from '../types';

const num = (value: unknown): number =>
  typeof value === 'number' && Number.isFinite(value) ? value : 0;

const str = (value: unknown): string => (typeof value === 'string' ? value : '');

const isRecord = (value: unknown): value is Record<string, unknown> =>
  typeof value === 'object' && value !== null && !Array.isArray(value);

/** reducer 的起点。写成函数而不是常量：常量会被多处 useReducer 共享同一份数组。 */
export function initial(): ChatState {
  return { session: '', messages: [], running: false };
}

const plus = (base: Usage | undefined, delta: Usage): Usage => ({
  in: (base?.in ?? 0) + delta.in,
  out: (base?.out ?? 0) + delta.out,
  cached: (base?.cached ?? 0) + delta.cached,
});

const nextId = (messages: ChatMessage[]): string => {
  const used = new Set(messages.map((message) => message.id));
  let n = messages.length + 1;
  while (used.has(`assistant-${n}`)) n += 1;
  return `assistant-${n}`;
};

/**
 * 往"当前这一轮"的 assistant 里写：只有它是最后一条时才追加，
 * 否则新开一条——App 发消息时会先放一条 user，靠它把上下两轮隔开。
 */
const grow = (state: ChatState, patch: (message: ChatMessage) => ChatMessage): ChatState => {
  const last = state.messages[state.messages.length - 1];
  if (!last || last.role !== 'assistant') {
    const fresh: ChatMessage = { id: nextId(state.messages), role: 'assistant', text: '' };
    return { ...state, messages: [...state.messages, patch(fresh)] };
  }
  const messages = state.messages.slice();
  messages[messages.length - 1] = patch(last);
  return { ...state, messages };
};

const startTool = (state: ChatState, call: ToolCall): ChatState =>
  grow(state, (message) => {
    const tools = message.tools ?? [];
    // 断线重连会重放同一批事件，已有同 id 就不再插：否则界面上留着一条永远转圈的行。
    return tools.some((item) => item.id === call.id) ? message : { ...message, tools: [...tools, call] };
  });

const endTool = (
  state: ChatState,
  id: string,
  name: string,
  patch: Partial<ToolCall>
): ChatState => {
  for (let i = state.messages.length - 1; i >= 0; i -= 1) {
    const tools = state.messages[i].tools;
    if (!tools || !tools.some((call) => call.id === id)) continue;
    const messages = state.messages.slice();
    messages[i] = {
      ...state.messages[i],
      tools: tools.map((call) => (call.id === id ? { ...call, ...patch } : call)),
    };
    return { ...state, messages };
  }
  // 没等到 tool.start 就来了 tool.end（重连、或打开会话时那一步已经跑完）：
  // 补一条完整的行，输出不能因为少了前半截就丢掉。
  return grow(state, (message) => ({
    ...message,
    tools: [...(message.tools ?? []), { id, name, args: {}, ...patch }],
  }));
};

export function reduce(state: ChatState, ev: Ev): ChatState {
  switch (ev.ev) {
    case 'session.start':
      return {
        ...state,
        session: str(ev.session) || state.session,
        running: true,
        error: undefined,
      };

    case 'text': {
      const delta = str(ev.delta);
      if (delta === '') return state;
      return grow(state, (message) => ({ ...message, text: message.text + delta }));
    }

    case 'thinking': {
      const delta = str(ev.delta);
      if (delta === '') return state;
      return grow(state, (message) => ({
        ...message,
        thinking: (message.thinking ?? '') + delta,
      }));
    }

    case 'tool.start':
      return startTool(state, {
        id: str(ev.id),
        name: str(ev.name),
        args: isRecord(ev.args) ? ev.args : {},
      });

    case 'tool.end': {
      const patch: Partial<ToolCall> = { ok: ev.ok !== false, body: str(ev.body) };
      if (typeof ev.ms === 'number') patch.ms = ev.ms;
      return endTool(state, str(ev.id), str(ev.name), patch);
    }

    case 'usage': {
      // 内核每步报一次，'in' 只带这一步真报上来的项，所以按 0 补齐后累加。
      const delta: Usage = { in: num(ev.in), out: num(ev.out), cached: num(ev.cached) };
      const next = { ...state, usage: plus(state.usage, delta) };
      const last = state.messages[state.messages.length - 1];
      // 只有这一轮已经有助手消息时才挂到它身上：为一笔用量凭空造一条空消息，
      // 界面上就会多一个空白气泡。
      if (!last || last.role !== 'assistant') return next;
      const messages = state.messages.slice();
      messages[messages.length - 1] = { ...last, usage: plus(last.usage, delta) };
      return { ...next, messages };
    }

    case 'turn.end':
      return {
        ...state,
        running: false,
        steps: typeof ev.steps === 'number' ? ev.steps : state.steps,
        toolCalls: typeof ev.tool_calls === 'number' ? ev.tool_calls : state.toolCalls,
      };

    case 'error':
      // 出错后不会再有 turn.end（loop 在错误里抛出），running 必须在这里落下来，
      // 否则发送按钮永远停在「停止」上。
      return {
        ...state,
        running: false,
        error: str(ev.message) || '内核报了一个没有说明的错误',
      };

    case 'session.end':
      return { ...state, running: false };

    // injection / compaction 目前界面上没有位置，等有组件要显示再在这里落字段。
    default:
      return state;
  }
}
