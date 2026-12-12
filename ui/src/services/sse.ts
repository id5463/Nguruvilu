import type { Ev } from '../types'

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

// 长连接而不是轮询。
//
// # 为什么换回来
//
// 这里以前是 250 毫秒轮询：界面最快 4 次/秒，模型在思考（不发增量）时 1 秒才刷
// 一次。而内核对每个流式增量都推一条事件 —— 也就是说绝大多数事件被人为扔掉了。
// 轮询当年是被逼的：宿主只有"一问一答"的 HTTP，没有长连接；现在 `/events` 有了
// （keep-alive + 15 秒心跳 + 落后时 `event: resync`），就没有理由再轮询。
//
// # 为什么还留着轮询
//
// `EventSource` 在浏览器放弃重连之后是**永久关闭**的，而这里没有别的信号能告诉
// 页面「内核还活着」。所以连不上就退回轮询：慢，但至少还在走。降级路径不优雅，
// 但比一块不动的界面诚实。

const POLL_MS = 250
const IDLE_MS = 1000
const BASE_MS = 1000
const MAX_MS = 30_000

const asError = (e: unknown): Error => (e instanceof Error ? e : new Error(String(e)))

const parse = (raw: string): Ev | null => {
  try {
    const value = JSON.parse(raw) as Ev
    return value && typeof value.ev === 'string' ? value : null
  } catch {
    return null
  }
}

/** 轮询兜底：原来的实现，只在长连接被浏览器彻底放弃之后用。 */
/** 连接句柄：断开，以及"现在看的是哪个对话"。 */
export type Link = { stop: () => void; setSession: (id: string) => void }

function poll(handlers: SseHandlers): Link {
  let since = 0
  let timer: ReturnType<typeof setTimeout> | null = null
  let attempt = 0
  let closed = false
  let started = false
  // 当前正在看哪个对话。后端拿它决定"这个对话有没有自己的进程、要不要转发过去"。
  // 注意这**不是**端口信息：前端只知道会话 id，不知道后面有几个进程。
  let session = ''

  const emitState = (state: LinkState) => {
    try { handlers.onState?.(state) } catch (e) { console.error('[poll] onState', e) }
  }

  const schedule = (ms: number) => {
    if (closed) return
    timer = setTimeout(() => { void tick() }, ms)
  }

  const tick = async () => {
    if (closed) return
    try {
      const query = session === '' ? `since=${since}` : `since=${since}&session=${encodeURIComponent(session)}`
      const response = await fetch(`/api/poll?${query}`, { cache: 'no-store' })
      if (!response.ok) throw new Error(`poll ${response.status}`)
      const payload = (await response.json()) as { version?: number; events?: unknown[]; gap?: boolean }
      if (!started) {
        started = true
        attempt = 0
        try { handlers.onOpen?.() } catch (e) { console.error('[poll] onOpen', e) }
        emitState('open')
      }
      if (payload.gap === true) {
        try { handlers.onResync?.() } catch (e) { console.error('[poll] onResync', e) }
      }
      const events = Array.isArray(payload.events) ? payload.events : []
      for (const raw of events) {
        if (typeof raw !== 'string') continue
        const ev = parse(raw)
        if (!ev) continue
        try { handlers.onEvent(ev) } catch (e) { console.error('[poll] onEvent', e) }
      }
      if (typeof payload.version === 'number') since = payload.version
      schedule(events.length > 0 ? POLL_MS : IDLE_MS)
    } catch (e) {
      attempt += 1
      const delayMs = Math.min(BASE_MS * 2 ** (attempt - 1), MAX_MS)
      emitState('retrying')
      try {
        handlers.onRetry?.({ attempt, delayMs })
        handlers.onError?.(asError(e))
      } catch { /* 回调自己炸了不该让循环停下 */ }
      schedule(delayMs)
    }
  }

  void tick()
  return {
    stop: () => {
      closed = true
      if (timer !== null) {
        clearTimeout(timer)
        timer = null
      }
      emitState('closed')
    },
    setSession: (id: string) => { session = id },
  }
}

/**
 * 接上内核的事件流。返回一个断开函数。
 *
 * 优先 `EventSource`（一个增量一条事件，浏览器自己重连）；只有它彻底放弃时才
 * 退回轮询。
 */
export function connect(handlers: SseHandlers): Link {
  if (typeof EventSource === 'undefined') return poll(handlers)

  let closed = false
  let attempt = 0
  let source: EventSource | null = null
  let fallback: Link | null = null

  const emitState = (state: LinkState) => {
    try { handlers.onState?.(state) } catch (e) { console.error('[sse] onState', e) }
  }

  // 浏览器放弃重连：退回轮询。只在 readyState 变成 CLOSED 时降级 —— CONNECTING
  // 是它在自己退避重连，不该插手。
  const degrade = () => {
    if (closed || fallback) return
    source?.close()
    source = null
    emitState('retrying')
    try { handlers.onError?.(new Error('长连接断了，改用轮询')) } catch { /* 忽略 */ }
    fallback = poll(handlers)
  }

  const open = () => {
    try {
      source = new EventSource('/events')
    } catch (e) {
      try { handlers.onError?.(asError(e)) } catch { /* 忽略 */ }
      fallback = poll(handlers)
      return
    }

    source.onopen = () => {
      if (closed) return
      attempt = 0
      try { handlers.onOpen?.() } catch (e) { console.error('[sse] onOpen', e) }
      emitState('open')
    }

    source.onmessage = (message) => {
      if (closed) return
      const ev = parse(message.data)
      if (!ev) return
      try { handlers.onEvent(ev) } catch (e) { console.error('[sse] onEvent', e) }
    }

    // 服务端在"落后太多、缓冲区已经把它要的那一段丢了"时发这一条。收到就重拉
    // 状态：漏掉的事件不可恢复，硬接下去只会让界面停在过去的某一帧。
    source.addEventListener('resync', () => {
      if (closed) return
      try { handlers.onResync?.() } catch (e) { console.error('[sse] onResync', e) }
    })

    source.onerror = () => {
      if (closed) return
      if (source !== null && source.readyState === EventSource.CLOSED) {
        degrade()
        return
      }
      attempt += 1
      emitState('retrying')
      try { handlers.onRetry?.({ attempt, delayMs: BASE_MS * 2 ** (attempt - 1) }) } catch { /* 忽略 */ }
    }
  }

  open()

  return {
    stop: () => {
      closed = true
      source?.close()
      source = null
      fallback?.stop()
      fallback = null
    },
    // SSE 那一支不需要会话：事件流本身不区分对话，界面自己按 session 过滤。
    setSession: () => { /* noop */ },
  }
}
