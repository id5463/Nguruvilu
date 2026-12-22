// 前端与内核之间唯一的共享形状。事件字段见 README「架构要点」与 lua 的 host.emit 处，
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

// （这里以前有 InjectionEv / CompactionEv：`injection`、`compaction` 两个事件名
// 是死契约 —— 内核的 `emit` 从没发过它们（真正的压缩事件叫 `compact`，已经在上面的
// CompactEv 里）。留着类型会让 `switch` 永远等不到这两支，改事件时也会被它误导。）

/**
 * 压缩。字段都可缺：内核只带这次真的有的那几个。
 *
 * 这条必须显示出来 —— 压缩不可逆（历史被改写成一条摘要），它发生时对话会突然
 * 变短、模型突然忘了前面的事。界面上一个字都不说的话，那看起来像模型抽风。
 */
export type CompactEv = EvBase & {
  ev: 'compact'
  version?: number
  summarized?: number
  pinned?: number
  tokens_before?: number
  tokens_after?: number
  // loop.lua:801 还发了这两个（消息条数，压缩前后）。
  from?: number
  to?: number
}

/** 没压成。reason 是给人看的一句话（"占了 3/128000"这种）。 */
export type CompactSkippedEv = EvBase & {
  ev: 'compact.skipped'
  reason?: string
  tokens?: number
  window?: number
  window_from?: string
}

/** 压缩生效了，但记录没写进会话文件 —— 下次启动会按未压缩的全量历史重放。 */
export type CompactRecordFailedEv = EvBase & {
  ev: 'compact.record_failed'
  reason?: string
}

/** 剪枝：过大的工具回显被截短（可逆，原文还在会话文件里）。 */
export type PruneEv = EvBase & {
  ev: 'prune'
  pruned?: number
  saved_chars?: number
  tokens?: number
  window?: number
}

/** 剪枝生效了，但剪枝记录没写进会话文件。 */
export type PruneRecordFailedEv = EvBase & {
  ev: 'prune.record_failed'
  reason?: string
}

/** 摘要失败，退回裁剪（loop.lua:768 发的）。 */
export type CompactFallbackEv = EvBase & {
  ev: 'compact.fallback'
  reason?: string
  dropped?: number
  tokens_before?: number
  tokens_after?: number
  window?: number
  window_from?: string
}

/** 摘要后仍超窗，硬截断到装得下（loop.lua:815 发的）。 */
export type CompactDroppedEv = EvBase & {
  ev: 'compact.dropped'
  dropped?: number
  tokens_before?: number
  tokens_after?: number
}

/** 请求失败/只思考没正文后按退避重试（loop.lua:334 / :348 发的）。 */
export type LlmRetryEv = EvBase & {
  ev: 'llm.retry'
  attempt?: number
  reason?: string
  wait_ms?: number
  idle_secs?: number
  effort?: string
}

/** 包集合变了（对话中途换包），下一步请求会带新的工具表。 */
export type PacksEv = EvBase & {
  ev: 'packs'
  generation?: number
  tools?: number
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
  | CompactEv
  | CompactSkippedEv
  | CompactRecordFailedEv
  | CompactFallbackEv
  | CompactDroppedEv
  | PruneEv
  | PruneRecordFailedEv
  | PacksEv
  | LlmRetryEv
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

/**
 * 一条消息里的一个片段，**按事件到达顺序**。
 *
 * 为什么不能只有 `text` + `tools[]`：模型经常"说一句 → 调工具 → 再说一句"。
 * 两个字段的模型会把所有正文并成一整块、所有工具排到最后，于是界面显示的是
 * "对话在前、工具在后"，和实际发生的顺序对不上（用户点出来的问题）。
 */
export type Part =
  | { kind: 'text'; text: string }
  | { kind: 'thinking'; text: string }
  | { kind: 'tool'; id: string }

export type ChatMessage = {
  /** 按发生顺序的片段。历史消息可能没有（老会话），渲染时退回 text + tools。 */
  parts?: Part[]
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
  /** 会话文件的最后写入时间（秒）。"最后回复时间"就是它。 */
  mtime?: number
  /** 这个对话自己点名的包；没有就是"按全局"。 */
  packs?: string[]
}

/** 内核 JSONL 里的一条消息，session.read 原样带回来。 */
export type KernelMessage = {
  id: string
  role: string
  content?: string | null
  tool_calls?: { id: string; name: string; arguments: string }[]
  /** 这一轮模型输出的思考（内核落盘时写进 reasoning）。 */
  reasoning?: string
  tool_call_id?: string
  name?: string
  images?: { url: string; detail?: string }[]
  idx?: number
  line?: number
  type?: string
  created_at?: string
  /**
   * 后端发的"这条还在流"的标记：`session_read.rs` 合并 `.partial` 草稿时补的
   * `streaming:true` 消息。前端目前不读它（流式态由事件驱动），但字段确实在
   * JSON 里 —— 以前类型里没有它，`hydrate` 拿到的对象和类型声明对不上。
   */
  streaming?: boolean
}

export type SessionRead = {
  id: string
  /** 这个会话一共多少条（不是返回了几条）。 */
  total: number
  /** 返回的这一段从第几条开始（1 起）。 */
  from: number
  /** 还有更早的没发。 */
  has_more?: boolean
  messages: KernelMessage[]
}
