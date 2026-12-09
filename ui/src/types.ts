// 前端与内核之间唯一的共享形状。字段名照抄 docs/契约.md 第四节，
// 改这里等于改内核，别在别处另造一套再翻译。

// ---------- 事件 ----------

/** 每个事件必带的两个字段（契约 §4.1 规则 1）。 */
type EvBase = {
  ev: string
  session: string
}

export type SessionStartEv = EvBase & {
  ev: 'session.start'
  model: string
}

/** 流式正文。用 delta 而不是 text：text 只出现在工具的完整结果里。 */
export type TextEv = EvBase & {
  ev: 'text'
  delta: string
}

export type ThinkingEv = EvBase & {
  ev: 'thinking'
  delta: string
}

export type ToolStartEv = EvBase & {
  ev: 'tool.start'
  name: string
  args: Record<string, unknown>
  id: string
}

export type ToolEndEv = EvBase & {
  ev: 'tool.end'
  name: string
  id: string
  ok: boolean
  body: string
  ms: number
}

/**
 * `in` 是输入 token 数（JS 里 `usage.in` 合法，别改成 input）。
 * 三个都可缺：内核只带这次真报上来的那几项（agent/loop.lua:176），累加时按 0 补。
 */
export type UsageEv = EvBase & {
  ev: 'usage'
  in?: number
  out?: number
  cached?: number
}

export type InjectionEv = EvBase & {
  ev: 'injection'
  activated: string[]
  budget_used: number
}

export type CompactionEv = EvBase & {
  ev: 'compaction'
  removed: number
  kept: number
}

export type TurnEndEv = EvBase & {
  ev: 'turn.end'
  steps: number
  tool_calls: number
  ms?: number
}

export type ErrorEv = EvBase & {
  ev: 'error'
  message: string
}

export type SessionEndEv = EvBase & {
  ev: 'session.end'
}

export type Ev =
  | SessionStartEv
  | TextEv
  | ThinkingEv
  | ToolStartEv
  | ToolEndEv
  | UsageEv
  | InjectionEv
  | CompactionEv
  | TurnEndEv
  | ErrorEv
  | SessionEndEv

export type EvName = Ev['ev']

// ---------- 界面上的消息 ----------

export type Role = 'user' | 'assistant' | 'tool' | 'system'

export type Usage = {
  in: number
  out: number
  cached: number
}

/** 一次工具调用。ok 缺省表示还没收到 tool.end，也就是"运行中"。 */
export type ToolCall = {
  id: string
  name: string
  args: Record<string, unknown>
  ok?: boolean
  body?: string
  ms?: number
}

export type ChatMessage = {
  id: string
  role: Role
  text: string
  /** 思考块，累积自 thinking 事件的 delta。 */
  thinking?: string
  tools?: ToolCall[]
  usage?: Usage
  /** 只在 role 为 tool 时出现，指向它回答的那次调用。 */
  toolCallId?: string
  name?: string
  error?: string
  /** 分支关系：父亲是谁、父亲当前选中哪个孩子（services/branches.ts）。 */
  parentId?: string | null
  selectedChildId?: string
  at?: number
}

/** 归并事件得到的状态，唯一持有者在 app/App.tsx 的 useReducer。 */
export type ChatState = {
  session: string
  messages: ChatMessage[]
  running: boolean
  usage?: Usage
  steps?: number
  toolCalls?: number
  error?: string
}

// ---------- 会话 ----------

/** 会话清单的一项。注意 messages 是条数，不是数组（内核 session.list 的约定）。 */
export type Session = {
  id: string
  title: string
  messages: number
  running: boolean
  updated_at: string
}

/** 内核 JSONL 里的一条消息，session.read 原样带回来。 */
export type KernelMessage = {
  id: string
  role: string
  content?: string | null
  tool_calls?: { id: string; name: string; arguments: string }[]
  tool_call_id?: string
  name?: string
  images?: { url: string; detail?: string }[]
  idx?: number
  line?: number
  type?: string
  created_at?: string
}

export type SessionRead = {
  id: string
  total: number
  from: number
  messages: KernelMessage[]
}
