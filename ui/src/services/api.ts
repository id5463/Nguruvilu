/**
 * 内核 HTTP 接口的唯一出口（总则第三节：组件不发请求）。
 *
 * 失败一律抛 Error，不返回空数组/空对象：列表页上的空状态必须等于"真的没有会话"，
 * 否则网络断了和没有历史长得一模一样，用户没法自己判断。
 */

import type { Session, SessionRead } from '../types'

/**
 * 这个页面挂在哪个前缀下。
 *
 * 壳（大前端）里每个对话是一个 iframe，地址是 `/c/<会话>/`；这时所有请求都要
 * 带上这个前缀，才会落到那个对话自己的进程上。直接打开（根路径）时是空串。
 */
export function base(): string {
  const m = /^\/c\/([^/]+)/.exec(typeof location === 'undefined' ? '' : location.pathname)
  return m ? `/c/${m[1]}` : ''
}

const PROMPT_PATH = '/api/prompt'
const SESSIONS_PATH = '/api/sessions'
const CANCEL_PATH = '/api/cancel'

/**
 * 一次请求最多等多久。
 *
 * 为什么要有：`fetch` 默认永远不等 —— 服务端不答（进程挂了、连接被中间层吞掉、
 * 正在跑的回合占着单线程）时，那个 promise 就永远悬着。表现是"点了发送/点开
 * 会话，界面什么都不发生，也不报错"，而用户没有任何办法知道是慢还是死。
 *
 * 30 秒：这些接口都是本地进程的读盘/排队（`/api/prompt` 只入队就回），正常是
 * 毫秒级；能超过 30 秒的只有"这份进程已经不在了"或"盘卡住了"。不设更短是因为
 * 第一次读会话文件、或 fork 一段长历史时确实可能慢上几秒。
 */
const TIMEOUT_MS = 30_000
/** 读整份会话要多给一点：它是唯一一个"确实会把几十 MB 从盘上读一遍"的接口。 */
const READ_TIMEOUT_MS = 120_000

/** 超时抛出来的那个错误。调用方用它和"服务端说不"分开（`isTimeout`）。 */
export class TimeoutError extends Error {
  constructor(message: string) {
    super(message)
    // name 一起带上：控制台里一眼看得出这是超时而不是服务端回绝。
    this.name = 'TimeoutError'
  }
}

/** 这个失败是"等太久"而不是"服务端拒绝"。App 用它决定要不要提示"可能是后端没在跑"。 */
export const isTimeout = (e: unknown): boolean =>
  e instanceof TimeoutError || (e instanceof Error && e.name === 'TimeoutError')

// 服务端的错误体有三种形状（{"error":"..."}、{"error":{"message":"..."}}、裸文本），
// 界面只需要一句能给人看的话，所以在这里抹平而不是让每个调用方各猜一遍。
const reasonOf = (status: number, body: string): string => {
  const text = body.trim()
  try {
    const parsed: unknown = JSON.parse(text)
    if (typeof parsed === 'string') {
      return parsed || `HTTP ${status}`
    }
    const record = parsed as { error?: unknown; message?: unknown }
    const error = record?.error
    if (typeof error === 'string' && error !== '') {
      return error
    }
    if (typeof record?.message === 'string' && record.message !== '') {
      return record.message
    }
    const nested = (error as { message?: unknown })?.message
    if (typeof nested === 'string' && nested !== '') {
      return nested
    }
  } catch {
    // 不是 JSON：后面直接展示原文
  }
  return text === '' ? `HTTP ${status}` : text.slice(0, 300)
}

/**
 * 服务端的 404 有时候带诊断字段（exists / home / file / note）。把它们也带上：
 * 只显示一句"没有这个会话"会让"文件不在"和"文件在但读不出来"看起来是同一件事，
 * 而那两种原因的修法完全不同。
 */
const detailOf = (body: string): string => {
  try {
    const parsed = JSON.parse(body) as Record<string, unknown>
    const parts: string[] = []
    if (typeof parsed.note === 'string') parts.push(parsed.note)
    // `exists` 是 404 体里那个布尔：文件在不在磁盘上。`note` 只是把它翻成了一句话，
    // 两者一起给出来，排错的人就不用从中文句子反推布尔值（而且 note 可能变，
    // 这个布尔是它背后的真相）。
    if (typeof parsed.exists === 'boolean') parts.push(`文件存在=${parsed.exists ? '是' : '否'}`)
    if (typeof parsed.home === 'string') parts.push(`home=${parsed.home}`)
    if (typeof parsed.file === 'string') parts.push(`file=${parsed.file}`)
    if (Array.isArray(parsed.near) && parsed.near.length > 0) parts.push(`附近=${parsed.near.join(', ')}`)
    return parts.length === 0 ? '' : `\n${parts.join('\n')}`
  } catch {
    return ''
  }
}

const send = async (path: string, init: RequestInit, timeoutMs = TIMEOUT_MS): Promise<unknown> => {
  // 超时用 AbortController 而不是 Promise.race：race 只是"先给结果"，请求还在跑
  // —— 那个连接会一直占着（浏览器的每主机连接数只有 6），而且迟到回来的响应
  // 会有人去读它。abort 是把连接真的掐掉。
  const control = typeof AbortController === 'function' ? new AbortController() : null
  const timer = control === null ? null : setTimeout(() => control.abort(), timeoutMs)
  let response: Response
  try {
    response = await fetch(base() + path, control === null ? init : { ...init, signal: control.signal })
  } catch (cause) {
    if (timer !== null) clearTimeout(timer)
    // abort 之后 fetch 抛的是 AbortError，但它和"网络断了"在同一个 catch 里：
    // 必须分开报，否则用户看到的是"请求没发出去"而真正的原因是"等太久"。
    if (control !== null && control.signal.aborted) {
      throw new TimeoutError(`${path} 等了 ${Math.round(timeoutMs / 1000)} 秒没有回应：后端可能没在跑，或者这一步太慢`)
    }
    // fetch 只在请求没到达服务端时 reject；这句话要和"服务端说不"区分开。
    const detail = cause instanceof Error ? cause.message : String(cause)
    throw new Error(`${path} 请求没发出去：${detail}`)
  }
  // 读 body 也要在超时之内：头部回来、body 卡住（大文件读到一半）同样会永远挂着。
  // 读一次就够 —— `reasonOf`/`detailOf` 用的是同一个 `text`，不存在读两次 body。
  let text = ''
  try {
    text = await response.text()
  } catch {
    // body 读不出来：超时掐断的话要说是超时；否则当成空 body 走下面的分支
    // （空 body + 非 2xx 仍然报 HTTP 状态，不会是"静默成功"）。
    if (control !== null && control.signal.aborted) {
      throw new TimeoutError(`${path} 响应读到一半停了（${Math.round(timeoutMs / 1000)} 秒）：后端可能没在跑`)
    }
    text = ''
  }
  if (timer !== null) clearTimeout(timer)
  if (!response.ok) {
    throw new Error(`${path} 失败（HTTP ${response.status}）：${reasonOf(response.status, text)}${detailOf(text)}`)
  }
  if (text.trim() === '') {
    return undefined
  }
  try {
    return JSON.parse(text)
  } catch {
    throw new Error(`${path} 返回的不是 JSON：${text.slice(0, 300)}`)
  }
}

const post = (path: string, body: object): Promise<unknown> =>
  send(path, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify(body),
  })

// 空字符串会让内核白跑一回合（还可能计费），所以在门口拦住而不是交给服务端。
const requiredId = (who: string, value: string): void => {
  if (typeof value !== 'string' || value.trim() === '') {
    throw new Error(`${who}：会话 id 是必填的非空字符串`)
  }
}

/**
 * 发一条用户消息。`session` 省略表示新开一个会话，由内核分配 id 并在回执里带回；
 * 回执形状没进契约，所以按"可能是任何对象"处理，调用方自己取 `session`。
 */
export async function prompt(text: string, session?: string): Promise<{ session?: string }> {
  if (typeof text !== 'string' || text.trim() === '') {
    throw new Error('prompt：消息文本是空的')
  }
  const body = await post(PROMPT_PATH, session ? { text, session } : { text })
  return typeof body === 'object' && body !== null ? (body as { session?: string }) : {}
}

/** 列会话。形状不对就抛错——静默返回 [] 会让列表页骗人说"你没有历史"。 */
export async function sessions(): Promise<Session[]> {
  const body = await send(SESSIONS_PATH, { method: 'GET' })
  const list = Array.isArray(body) ? body : (body as { sessions?: unknown })?.sessions
  if (!Array.isArray(list)) {
    throw new Error(`${SESSIONS_PATH} 返回的形状不是会话数组：${JSON.stringify(body)?.slice(0, 300)}`)
  }
  return list as Session[]
}

/** 打开一个会话（契约 5.3 的 session.read）。正在跑的会话也能读。 */
export async function openSession(id: string, tail?: number): Promise<SessionRead> {
  requiredId('openSession', id)
  // 不带 tail 时服务端只回最近 40 条：整份会话可能有几十 MB 内联截图，
  // 实测传一次要 286 秒。要更早的由界面显式要。
  const query = typeof tail === 'number' ? `?tail=${tail}` : ''
  const path = `${SESSIONS_PATH}/${encodeURIComponent(id)}${query}`
  // 读会话是唯一一个"真会把几十 MB 从盘上读一遍"的接口：给它放宽超时，否则
  // 一份大历史会被自己的 30 秒掐死 —— 而那看起来像"这个会话打不开"。
  const body = await send(path, { method: 'GET' }, READ_TIMEOUT_MS)
  const messages = (body as SessionRead | undefined)?.messages
  if (!Array.isArray(messages)) {
    throw new Error(`${path} 没有返回 messages 数组：${JSON.stringify(body)?.slice(0, 300)}`)
  }
  return body as SessionRead
}

/** 让这一回合停下来。停一个已经停了的会话不算错，服务端自己判定。 */
export async function cancel(session: string): Promise<void> {
  requiredId('cancel', session)
  // 会话 id 也放进查询串：后端靠它找到"正在跑这一轮的那份进程"并把停止送过去。
  // 只放在请求体里的话，转发那一层看不到（它按路径分派）。
  await post(`${CANCEL_PATH}?session=${encodeURIComponent(session)}`, { session })
}

export type AgentRow = {
  n: number
  id: string
  name: string
  job: string
  provider: string
  model: string
  task: string
  owner: string
  started_at: number
  updated_at: number
  status: 'running' | 'done' | 'stale'
  exit: number | null
  pid: number | null
  log_bytes: number
  label: string
}

/** 这个对话派过的子代理（读 delegate/index.json + jobs 状态；新的在前）。 */
export async function listAgents(session: string): Promise<AgentRow[]> {
  requiredId('listAgents', session)
  const path = `/api/agents?session=${encodeURIComponent(session)}`
  const body = await send(path, { method: 'GET' })
  const record = body as { ok?: boolean; agents?: unknown; error?: string }
  if (record?.ok !== true || !Array.isArray(record.agents)) {
    throw new Error(`${path} 失败：${record?.error ?? JSON.stringify(body)?.slice(0, 200)}`)
  }
  return record.agents as AgentRow[]
}

/** 一个子代理日志尾段的可读版（正文 + 工具 + 结束；只读尾 1MB、跳过 thinking）。 */
export async function agentLog(id: string, chars = 8000): Promise<string> {
  requiredId('agentLog', id)
  const path = `/api/agents/log?id=${encodeURIComponent(id)}&chars=${chars}`
  const body = await send(path, { method: 'GET' })
  const record = body as { ok?: boolean; readable?: string; error?: string }
  if (record?.ok !== true || typeof record.readable !== 'string') {
    throw new Error(`${path} 失败：${record?.error ?? JSON.stringify(body)?.slice(0, 200)}`)
  }
  return record.readable
}

/**
 * 从某条消息处开一条**独立的新对话**（不是同一文件里的兄弟分支）：
 * 新 session id + 新 jsonl（只复制到这条消息为止的历史），旧会话文件不动，
 * 新会话不继承旧会话的会话级设置（sessions/<旧>/settings.json 里的 packs 等）。
 */
export async function forkSession(session: string, at: string): Promise<{ session: string }> {
  requiredId('forkSession', session)
  requiredId('forkSession', at)
  const body = await post('/api/fork', { session, at })
  const record = body as { ok?: boolean; session?: string; error?: string }
  if (record?.ok !== true || typeof record.session !== 'string' || record.session === '') {
    throw new Error(`forkSession 失败：${record?.error ?? JSON.stringify(body)?.slice(0, 200)}`)
  }
  return { session: record.session }
}
