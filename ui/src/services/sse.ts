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
}

// 轮询而不是 EventSource。
//
// 内核的 Lua 只有一个线程，EventSource 要让连接一直开着，那条连接就得占一个
// 能调 Lua 的线程——而 Lua 状态不能跨线程。轮询是「有没有新事件？」这样一个
// 立刻能答的问题，答完就释放。环回上一秒几次的成本可以忽略。
const POLL_MS = 250
const IDLE_MS = 1000
const BASE_MS = 1000
const MAX_MS = 30_000

function asError(e: unknown): Error {
  return e instanceof Error ? e : new Error(String(e))
}

export function connect(handlers: SseHandlers): () => void {
  let since = 0
  let timer: ReturnType<typeof setTimeout> | null = null
  let attempt = 0
  let closed = false
  let started = false

  const emitState = (state: LinkState) => {
    try {
      handlers.onState?.(state)
    } catch (e) {
      console.error('[poll] onState handler threw', e)
    }
  }

  const schedule = (ms: number) => {
    if (closed) return
    timer = setTimeout(() => {
      void tick()
    }, ms)
  }

  const tick = async () => {
    if (closed) return
    try {
      const response = await fetch(`/api/poll?since=${since}`, { cache: 'no-store' })
      if (!response.ok) {
        throw new Error(`poll ${response.status}`)
      }
      const payload = (await response.json()) as { version?: number; events?: unknown[] }

      // 只有真的收到回应才算连通：控制台里的「连上就断」不该把退避压在 1 秒。
      if (!started) {
        started = true
        attempt = 0
        try {
          handlers.onOpen?.()
        } catch (e) {
          console.error('[poll] onOpen handler threw', e)
        }
        emitState('open')
      }

      const events = Array.isArray(payload.events) ? payload.events : []
      for (const raw of events) {
        if (typeof raw !== 'string') continue
        let ev: Ev
        try {
          ev = JSON.parse(raw) as Ev
        } catch {
          continue
        }
        if (!ev || typeof ev.ev !== 'string') continue
        try {
          handlers.onEvent(ev)
        } catch (e) {
          console.error('[poll] onEvent handler threw', e)
        }
      }
      if (typeof payload.version === 'number') {
        since = payload.version
      }
      schedule(events.length > 0 ? POLL_MS : IDLE_MS)
    } catch (e) {
      attempt += 1
      const delayMs = Math.min(BASE_MS * 2 ** (attempt - 1), MAX_MS)
      emitState('retrying')
      try {
        handlers.onRetry?.({ attempt, delayMs })
        handlers.onError?.(asError(e))
      } catch {
        // 回调自己炸了不该让循环停下
      }
      schedule(delayMs)
    }
  }

  void tick()

  return () => {
    closed = true
    if (timer !== null) {
      clearTimeout(timer)
      timer = null
    }
    emitState('closed')
  }
}
