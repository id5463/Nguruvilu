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

// 落一条 system 消息。系统提示要留在记录里，而不是一闪而过的浮层。
let said = 0;
const say = (state: ChatState, role: ChatMessage['role'], text: string): ChatState => {
  if (text.trim() === '') return state;
  said += 1;
  return {
    ...state,
    messages: [...state.messages, { id: `sys-${Date.now().toString(36)}-${said}`, role, text }],
  };
};

/** 末尾是正文片段就并进去，否则新起一个。 */
function appendText(message: ChatMessage, delta: string): ChatMessage {
  const parts = message.parts ? message.parts.slice() : [];
  const last = parts[parts.length - 1];
  if (last && last.kind === 'text') {
    parts[parts.length - 1] = { kind: 'text', text: last.text + delta };
  } else {
    parts.push({ kind: 'text', text: delta });
  }
  return { ...message, parts };
}

/** 末尾是思考片段就并进去，否则新起一段。 */
function appendThinking(message: ChatMessage, delta: string): ChatMessage {
  const parts = message.parts ? message.parts.slice() : [];
  const last = parts[parts.length - 1];
  if (last && last.kind === 'thinking') {
    parts[parts.length - 1] = { kind: 'thinking', text: last.text + delta };
  } else {
    parts.push({ kind: 'thinking', text: delta });
  }
  return { ...message, parts };
}
/** 往最后一条助手消息的片段序列里追加一项（没有助手消息就先造一条）。 */
function appendPart(state: ChatState, part: ChatMessage['parts'] extends (infer _P)[] | undefined ? { kind: 'text'; text: string } | { kind: 'tool'; id: string } : never): ChatState {
  return grow(state, (message) => ({
    ...message,
    parts: [...(message.parts ?? []), part],
  }));
}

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
      return grow(state, (message) => appendText({ ...message, text: message.text + delta }, delta));
    }

    case 'thinking': {
      const delta = str(ev.delta);
      if (delta === '') return state;
      // 思考也要按顺序落进片段里。
      //
      // 以前只往 message.thinking 这个字符串上叠，于是"说一句 → 想一下 → 调工具 →
      // 再想一下"的所有思考被并成**一整块**，永远显示在最上面（用户说的
      // "所有思考都在一起"）。
      return grow(state, (message) => appendThinking({
        ...message,
        thinking: (message.thinking ?? '') + delta,
      }, delta));
    }

    case 'tool.start': {
      const id = str(ev.id);
      const next = startTool(state, {
        id,
        name: str(ev.name),
        args: isRecord(ev.args) ? ev.args : {},
      });
      // 工具在这一刻被调起：在片段序列里落一个位置，后面再来的正文排在它后面。
      return appendPart(next, { kind: 'tool', id });
    }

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

    // 压缩 / 剪枝 / 包变更 —— 界面上必须说出来。
    //
    // 这三件事有几个共同点：**不可逆**（历史被改写、输出被截断）、**花时间**
    // （一次摘要调用）、**用户看不见**（它们不是消息，是过程）。一条都不显示的
    // 后果很具体：对话突然变短、模型突然忘了前面的事、突然多了几个工具，而界面上
    // 一个字都没有 —— 那看起来像模型自己抽风了。
    //
    // 落成一条 system 消息而不是浮层：它要和上下文一样留在记录里，事后能对着看。
    case 'compact': {
      const parts = ['上下文已压缩']
      if (typeof ev.summarized === 'number') parts.push(`合并了 ${ev.summarized} 条消息`)
      if (typeof ev.tokens_before === 'number' && typeof ev.tokens_after === 'number') {
        parts.push(`${ev.tokens_before} → ${ev.tokens_after} token`)
      }
      if (typeof ev.version === 'number') parts.push(`第 ${ev.version} 版摘要`)
      if (typeof ev.pinned === 'number') parts.push(`原样保留 ${ev.pinned} 条`)
      return say(state, 'system', parts.join('，'))
    }

    case 'compact.skipped':
      // 只在它说明了理由时落一条：没有理由的「跳过」是噪音，有理由的是线索。
      return str(ev.reason) !== '' ? say(state, 'system', `这次没压缩：${str(ev.reason)}`) : state

    case 'compact.record_failed':
      return say(state, 'system', `压缩已经生效，但没记进会话文件：${str(ev.reason)}`)

    case 'prune': {
      const bits: string[] = []
      if (typeof ev.pruned === 'number') bits.push(`剪短了 ${ev.pruned} 条过大的工具回显`)
      if (typeof ev.saved_chars === 'number') bits.push(`省下 ${ev.saved_chars} 字符`)
      return say(state, 'system', bits.length > 0 ? bits.join('，') : '剪掉了一些过大的工具回显')
    }

    case 'packs':
      return say(state, 'system',
        typeof ev.tools === 'number' ? `包集合变了，现在有 ${ev.tools} 个工具` : '包集合变了')

    // loop.lua 真会发的另外四条，以前落到 default 被静默丢掉：
    //   llm.retry —— 请求失败/只思考没正文后按退避重试（用户看到的「突然卡了几秒」就这一条）；
    //   compact.fallback / compact.dropped —— 摘要失败退回裁剪、或摘要后仍超窗被硬截断，
    //     这是「模型突然忘事」的直接原因；
    //   prune.record_failed —— 剪枝生效但没记进会话文件。
    case 'llm.retry': {
      // 重试 = 内核丢弃这一次失败尝试的半截输出、重发同一个模型请求。
      // 旧逻辑往消息列表里插一条 system「重试请求」消息：它把当前 assistant 气泡截断，
      // 下一次 thinking 来时 grow() 看到最后一条是 system，就新开一个 assistant 气泡 ——
      // 旧气泡里留着半截思考（屏幕上就是一坨“思考到一半中断”的幽灵块），新思考又另起一坨。
      // 这里把本次失败尝试尚未产生工具调用的半截 thinking/text 片段清掉、不插 system 消息，
      // 新尝试的思考直接接在同一条助手消息里（已完成的前面工具步骤一律保留）。
      const last = state.messages[state.messages.length - 1];
      if (!last || last.role !== 'assistant') return state;
      const parts = last.parts ?? [];
      let cut = parts.length;
      while (cut > 0 && parts[cut - 1].kind !== 'tool') cut -= 1;
      if (cut !== parts.length) {
        const kept = parts.slice(0, cut);
        const text = kept.reduce((acc, p) => (p.kind === 'text' ? acc + p.text : acc), '');
        const thinking = kept.reduce((acc, p) => (p.kind === 'thinking' ? acc + p.text : acc), '');
        const messages = state.messages.slice();
        messages[messages.length - 1] = { ...last, parts: kept, text, thinking };
        return { ...state, messages };
      }
      if ((last.tools ?? []).length === 0 && (last.thinking !== '' || last.text !== '')) {
        const messages = state.messages.slice();
        messages[messages.length - 1] = { ...last, text: '', thinking: '' };
        return { ...state, messages };
      }
      return state;
    }

    case 'compact.fallback':
      return say(state, 'system',
        `摘要失败，退回裁剪${str(ev.reason) !== '' ? `（${str(ev.reason)}）` : ''}`)

    case 'compact.dropped':
      return say(state, 'system',
        typeof ev.dropped === 'number'
          ? `摘要后仍超窗口，硬截断了 ${ev.dropped} 条消息`
          : '摘要后仍超窗口，硬截断了一些消息')

    case 'prune.record_failed':
      return say(state, 'system', `剪枝生效了，但没记进会话文件：${str(ev.reason)}`)

    default:
      return state;
  }
}
