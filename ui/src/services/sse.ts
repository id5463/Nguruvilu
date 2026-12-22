import type { Ev } from '../types'
import { base } from './api'

export type LinkState = 'open' | 'retrying' | 'closed'

export interface RetryInfo {
  attempt: number
  delayMs: number
}

export interface SseHandlers {
  onEvent: (ev: Ev) => void
  onOpen?: () => void
  onError?: (err: Error) => void
  onRetry?: (info: RetryInfo) => void
  onState?: (state: LinkState) => void
  /** 服务端说「你漏了事件，重拉一次状态」时调用（长连接落后过多会发这个）。 */
  onResync?: () => void
}

/** 连接句柄：断开，以及"现在看的是哪个对话"。 */
export type Link = { stop: () => void; setSession: (id: string) => void }

// 一条长连接，没有轮询。
//
// # 为什么删掉轮询
//
// v1 就是 `GET /events` 一条流，用了一个月没出过问题；我在这里加过一条 250ms 轮询
// 兜底，等于两套事件语义并存：断流时界面用另一条路补，补出来的顺序、去重、
// "漏事件"的判断全都要再写一遍，而且两边能悄悄不一致。
//
// # 断了怎么办
//
// `EventSource` 自己会重连，服务端有 15 秒心跳；如果服务端发现订阅者落后太多，
// 会发一条 `event: resync`，这里转成 `onResync()` 让界面重新拉一次会话状态。
// 这就是 v1 的做法，也够用。
const BASE_MS = 1000
const MAX_MS = 30_000
/**
 * 记住多少条已经送过的帧。
 *
 * 服务端的缓冲区是 `CAP = 2000`（`host/http.rs:144`）：断线重连最多能重放这么多条，
 * 所以记 4096 条就够把那一段全盖住；再多只是白占内存（一条几百字节）。
 * 超了整表清空重来 —— 和 Markdown 的公式缓存同一个取舍：条目数本身已经封住了内存，
 * 按 LRU 记账换来的只是"更精确的边界"，不值那些代码。
 */
const SEEN_MAX = 4096

const asError = (e: unknown): Error => (e instanceof Error ? e : new Error(String(e)))

const parse = (raw: string): Ev | null => {
  try {
    const value = JSON.parse(raw) as Ev
    return value && typeof value.ev === 'string' ? value : null
  } catch {
    return null
  }
}

/**
 * 接上内核的事件流。返回一个句柄。
 *
 * 事件流本身不区分对话：一条流里会有别的会话的事件，界面按 `ev.session` 自己过滤。
 * `setSession` 只是为了界面知道"当前在看哪个对话"，不参与协议。
 */
export function connect(handlers: SseHandlers): Link {
  let closed = false
  let attempt = 0
  let source: EventSource | null = null
  let reopen: ReturnType<typeof setTimeout> | null = null
  // 这条连接**曾经连通过**。断线重连之后它就是 true —— 重连成功时要靠它知道
  // "中间漏了一段"，而不是当成第一次连上。
  let everOpen = false

  const emitState = (state: LinkState) => {
    try {
      handlers.onState?.(state)
    } catch (e) {
      console.error('[events] onState', e)
    }
  }

  const schedule = (ms: number) => {
    if (closed) return
    if (reopen !== null) clearTimeout(reopen)
    reopen = setTimeout(() => {
      reopen = null
      open()
    }, ms)
  }

  // 这一条连接里已经送过哪些帧。跨连接也要记：断线重连后浏览器可能带上
  // `Last-Event-ID` 把没确认的那段**重放**一遍，而我们松手重连时也可能从
  // 服务端的缓冲区里再读一次同一批 —— 同一段正文叠两遍、同一个 tool id 插两回。
  //
  // 判据是「id + 载荷」都对上，而不是单调递增的 max id 水位线：
  // 服务端每重启一次，`host/http.rs` 里 bus 的 head 从 0 重来，只看 id 大小会把
  // 重启后的头几百条全当成"旧帧"丢掉 —— 那是比重复更坏的错。
  //
  // 同一个 id 出现**不同**载荷 = 服务端重启过（一次运行里 head 只增不减，同一 id
  // 不可能装两条不同的东西）。这时整表作废重来，而不是只覆盖这一条：不然重启后
  // 后面那些 id+载荷恰好和旧的一样的帧还是会被当成"重复"丢掉。
  const seenAt = new Map<string, string>()

  const seen = (event: MessageEvent): boolean => {
    const id = event.lastEventId
    if (typeof id !== 'string' || id === '') return false
    const data = event.data
    const before = seenAt.get(id)
    if (before === data) return true
    if (before !== undefined) seenAt.clear()
    else if (seenAt.size >= SEEN_MAX) seenAt.clear()
    seenAt.set(id, data)
    return false
  }

  const open = () => {
    if (closed) return
    // 万一已经有一条活着（重连路径重叠），先关掉它：两条流同时活着会把同一批事件
    // 送两遍 —— 界面上就是同一段正文叠两遍、同一个 tool id 插两回。
    if (source !== null) {
      source.close()
      source = null
    }
    try {
      source = new EventSource(base() + '/events')
    } catch (e) {
      try {
        handlers.onError?.(asError(e))
      } catch {
        /* 回调自己炸了不该让流程停 */
      }
      attempt += 1
      emitState('retrying')
      schedule(Math.min(BASE_MS * 2 ** (attempt - 1), MAX_MS))
      return
    }

    source.onopen = () => {
      if (closed) return
      attempt = 0
      // 这条连接以前通过、现在又通了 = 中间有一段我们没看见。事件流不存历史
      // （`host/http.rs:1177` 的起点就是"现在"），所以那段里发过的 text/thinking
      // 增量是**永久丢了**：光靠续读会让界面停在半句上，而没有任何地方报错。
      // 先把这件事说出去（`onResync` 的语义正是"重拉一次状态"），再报 open。
      const wasDown = everOpen
      everOpen = true
      if (wasDown) {
        try {
          handlers.onResync?.()
        } catch {
          /* 忽略 */
        }
      }
      try {
        handlers.onOpen?.()
      } catch {
        /* 忽略 */
      }
      emitState('open')
    }

    source.onmessage = (event) => {
      if (closed) return
      // 同一帧送到了两遍就丢掉第二份（判据见 seen()）。放在 parse 之前：
      // 连 JSON.parse 都不用跑第二遍。
      if (seen(event)) return
      const parsed = parse(event.data)
      if (parsed) handlers.onEvent(parsed)
      // 注意：这一层**不做按会话的过滤**，也不要加。内核在 `lua/cli/main.lua:313/1159`
      // 会 emit `{ev:'sessions.changed'}` —— 它**没有 session 字段**，因为它不是某个
      // 对话的事而是"清单变了"。过滤是按 `ev.session` 在界面那边做的，一旦挪到
      // 这里，这类全局事件就再也进不了界面（`host/shell.html:378` 是认它的）。
    }

    // 服务端主动要求重拉：落后太多，续下去只会停在过去的某一帧。
    source.addEventListener('resync', () => {
      if (closed) return
      try {
        handlers.onResync?.()
      } catch {
        /* 忽略 */
      }
    })

    source.onerror = () => {
      if (closed) return
      // 浏览器自己会重连；只有它放弃（readyState = CLOSED）时才由我们重新开一条。
      if (source && source.readyState === EventSource.CLOSED) {
        source.close()
        source = null
        attempt += 1
        const delayMs = Math.min(BASE_MS * 2 ** (attempt - 1), MAX_MS)
        emitState('retrying')
        try {
          handlers.onRetry?.({ attempt, delayMs })
        } catch {
          /* 忽略 */
        }
        schedule(delayMs)
      }
    }
  }

  open()

  return {
    stop: () => {
      closed = true
      source?.close()
      source = null
      if (reopen !== null) {
        clearTimeout(reopen)
        reopen = null
      }
      emitState('closed')
    },
    // 前端只知道会话 id，不参与推送协议；保留接口是为了界面在切换对话时能记一笔。
    setSession: () => {
      /* 事件流不按会话分流，界面自己按 ev.session 过滤 */
    },
  }
}
