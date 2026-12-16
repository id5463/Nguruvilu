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

  const open = () => {
    if (closed) return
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
      try {
        handlers.onOpen?.()
      } catch {
        /* 忽略 */
      }
      emitState('open')
    }

    source.onmessage = (event) => {
      if (closed) return
      const parsed = parse(event.data)
      if (parsed) handlers.onEvent(parsed)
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
