// 具名插槽：壳只保证"这里有个容器"，里面放什么由包决定。
//
// # 为什么是 DOM 挂载，不是 React 组件
//
// 包是磁盘上的普通文件，不该被要求带 TypeScript、React 或构建工具。所以接口只有
// 一个：给你一块 HTMLElement，你自己往里放东西。React、Vue、裸 DOM、一段
// innerHTML 都行 —— 壳不关心，也就永远不会因为换了框架而拒绝一个包。
//
// 这是有意为之，不是疏漏：包和这个壳**同源**（`ui/` 里的 `slot.js` / `panel.html` /
// `theme.css` 由同一个 `/packs/<dir>/ui/…` 端点送出，`panel.html` 的 iframe 也是）。
// 包能往插槽里写什么，就等于它能对这个页面做什么 —— 所以「装一个包」和「运行一份
// 本机可执行代码」是同一件事。壳没法靠 sandbox 把风险收回来（同源之下没有边界可
// 收），真正的边界在装之前：用户自己看一眼那个包的 `ui/` 里写了什么。这里把话说
// 明白，比让接口看起来「安全」而让人误以为不用看，要诚实。
//
// # 为什么注册晚了也能挂上
//
// 包的 JS 是异步加载的，而插槽容器早就渲染好了。所以注册时如果已经有容器在等，
// 就立刻挂上去；反之容器出现时把已注册的都挂一遍。两条路都走通，顺序就不重要。

/**
 * 挂进插槽的东西。第二个参数是**上下文**：消息级插槽要告诉包"你挂在哪条消息上"，
 * 否则它只能去猜 DOM。壳只传普通值，不传 React 对象 —— 包的代码不该依赖壳的框架。
 */
export type SlotContext = {
  /** 消息级插槽：这条消息长什么样（role / text / id 都是普通字段）。 */
  message?: { id: string; role: string; text?: string; name?: string }
  /** 当前会话 id，消息级插槽里通常也要它。 */
  session?: string
  /** 当前会话启用了哪些包（会话自己点名的）；没有就是"按全局"。 */
  packs?: string[]
}

export type Mount = (host: HTMLElement, ctx?: SlotContext) => void | (() => void)

interface Entry {
  mount: Mount
  /** 是谁挂的。卸载时按它整批撤（一个包 / `kernel`）。 */
  owner: string
  /**
   * 这份贡献是给谁的。
   *
   * `undefined` / `global`：所有对话都看得见（主题、通用按钮）。
   * `session:<id>`：只有那个对话看得见（它自己的面板、自己的设置分区）。
   *
   * 为什么不换插槽而是过滤：插槽是一张**贡献表**，替换会连别人的一起拆掉，
   * 而且切换对话要重建整套 UI。过滤只是"画不画"，切对话几乎零成本。
   */
  scope?: string
  /**
   * 显示名。只有"壳要拿它当标题用"的插槽需要（比如设置页给包加的分区）：
   * 那种地方壳得先知道叫什么，才能把它做成导航项。
   */
  label?: string
}

/** 注册时可选的说明。 */
export type RegisterOptions = {
  /** 壳要拿它当标题时用（`settings.section`）。 */
  label?: string
  /**
   * 作用域。缺省 `global`（所有对话可见）。
   *
   * 想让"这个对话的面板只在这个对话出现"，就传 `session:<会话 id>`。
   */
  scope?: string
}

/**
 * 这份贡献在这个对话里该不该画。
 *
 * 规则（按顺序）：
 *   1. 显式 `scope: 'session:<id>'` —— 只给那个对话（逃生口，一般不用写）
 *   2. `owner` 是包（`pack:<包名>`）—— 看**这个对话启用了哪些包**
 *   3. 其它（壳自己的、没点名的）—— 一律画
 *
 * 注意包**不需要知道会话 id**：它照常 register，作用域由"会话点名了哪些包"决定。
 */
export function scoped(entry: Entry, session: string | undefined, packs?: string[]): boolean {
  const scope = entry.scope
  if (scope !== undefined && scope !== '' && scope !== 'global' && scope.startsWith('session:')) {
    if (session === undefined || session === '') return false
    return scope.slice("session:".length) === session
  }
  // 包的贡献：会话点名的包列表里没有它，就不画。
  if (entry.owner.startsWith('pack:') && Array.isArray(packs)) {
    const name = entry.owner.slice('pack:'.length)
    return packs.indexOf(name) >= 0
  }
  return true
}
/** 某个插槽里**对这个对话**可见的贡献。 */
export function visible(name: string, session: string | undefined, packs?: string[]): Entry[] {
  return (registry.get(name) ?? []).filter((entry) => scoped(entry, session, packs))
}

const registry = new Map<string, Entry[]>()
// 谁想知道"插槽里有没有东西"就订阅一份。右栏那个面板靠它决定要不要占 300px：
// 一个永远空着的 300px 列，是在最贵的地方浪费最贵的东西 —— 宽度。
const watchers = new Set<(name: string) => void>()

export function subscribe(watcher: (name: string) => void): () => void {
  watchers.add(watcher)
  return () => { watchers.delete(watcher) }
}

function announce(name: string): void {
  for (const watcher of watchers) {
    try { watcher(name) } catch { /* 订阅者自己炸了不该影响别人 */ }
  }
}
const hosts = new Map<string, Set<HTMLElement>>()
// 每个容器挂进来时用的 ctx（会话 / 点名了哪些包）。后到的注册要靠它判断该不该补挂 ——
// 不记的话，register 里的"给已有容器补挂"会绕过 visible()，过滤等于没做。
const hostCtx = new WeakMap<HTMLElement, SlotContext | undefined>()
// 每个容器只认第几条（`only`）。后到的注册也必须认它 —— 不记的话，设置页那种
// "一个包分区一个容器"（`<Slot only={n}>`）的容器一旦先建好、包后注册，就会把
// **所有**分区的设置全挂进同一个容器里（实测：`only=1` 的容器里长出 A,B,C 三条）。
const hostOnly = new WeakMap<HTMLElement, number | undefined>()
// 每个容器里已经挂了哪些，卸载时按容器清。WeakMap 而不是 Map：容器被丢掉时
// 这份记录也该一起走。
//
// 记录里除了清理函数还要留住 `entry` 与 `name`：`unregister(owner)` 撤掉一个包时
// 得知道"哪个容器里挂的是谁的、属于哪个插槽" —— 只存清理函数就只能整容器清，
// 那会把别的包一起拆掉。
type Mounted = {
  name: string
  entry: Entry
  cleanup?: () => void
  /**
   * 这一次挂载**自己**新加进容器的节点（mount 返回之后当场 diff 出来的）。
   *
   * 为什么不是"挂载前后的快照、卸载时把不是快照里的都删掉"：那样会把**这之后**
   * 别的包加进来的节点一起删掉（同一个容器里本来就住着好几条贡献）。逐个记清
   * 谁加了哪几个，卸载才只拆自己的。
   */
  nodes: ChildNode[]
}

const mounted = new WeakMap<HTMLElement, Mounted[]>()

/** 撤掉一条：先叫它自己的清理函数，再拿走它自己加进来的节点。 */
function teardown(item: Mounted): void {
  try {
    item.cleanup?.()
  } catch {
    /* 卸载失败不该挡住别的 */
  }
  // 没返回清理函数的贡献（包直接 append 一个节点就撒手的，demo 包就是这样）：
  // 靠这一句把节点收走。`remove()` 对已经不在树上的节点是空操作，所以
  // cleanup 已经删过的不会重复出错。记的是 `ChildNode`（`childNodes` 枚举出来的
  // 东西都有 `remove`），所以类型上不用强转。
  for (const node of item.nodes) node.remove()
}

/** 这个容器里立刻挂上一条，并把清理函数记下来。 */
function attach(name: string, host: HTMLElement, entry: Entry, ctx?: SlotContext): void {
  const list = mounted.get(host) ?? []
  // 同一份贡献在同一个容器里只该出现一次：`register` 的"给已有容器补挂"和
  // `mountInto` 是两条能通向同一个容器的路，都走一遍就会 append 两次 —— 界面上
  // 两条一模一样的按钮、两个 iframe，而卸载时只记了一份清理函数。
  if (list.some((item) => item.entry === entry)) return
  const before = new Set<Node>(Array.from(host.childNodes))
  const added = (): ChildNode[] =>
    Array.from(host.childNodes).filter((node): node is ChildNode => !before.has(node))
  try {
    const cleanup = entry.mount(host, ctx)
    // 一律记一条（没返回清理函数的也记）：记录本身就是"这个容器里已经挂过它"的
    // 凭据，缺了它，没 cleanup 的贡献会被补挂两次。
    list.push({ name, entry, cleanup: typeof cleanup === 'function' ? cleanup : undefined, nodes: added() })
    mounted.set(host, list)
  } catch (e) {
    // 一个包挂不上不该让整个界面白掉。说到明处，然后继续。
    console.error(`[slots] ${entry.owner} 挂进插槽失败`, e)
    const note = document.createElement('div')
    note.textContent = `界面插件 ${entry.owner} 出错：${e instanceof Error ? e.message : String(e)}`
    note.style.cssText = 'padding:6px 10px;font-size:12px;color:var(--danger,#d33a3a);'
    host.appendChild(note)
    // 报错框也算它的：卸载时跟着一起走，否则撤了包错误提示还留在原地。
    list.push({ name, entry, nodes: added() })
    mounted.set(host, list)
  }
}

/** 把一个插槽实现挂到某个容器上。返回卸载函数。 */
export function mountInto(
  name: string,
  host: HTMLElement,
  ctx?: SlotContext,
  /** 只挂第几条（从 0 起）。不传就是全挂。 */
  only?: number,
): () => void {
  const set = hosts.get(name) ?? new Set<HTMLElement>()
  set.add(host)
  hosts.set(name, set)
  hostCtx.set(host, ctx)
  hostOnly.set(host, only)
  // 只挂"对这个对话可见"的贡献；`only` 的序号也按过滤后的顺序算，
  // 这样设置页给每个包开的分区仍然一一对应。
  const all = visible(name, ctx?.session, ctx?.packs)
  const picked = typeof only === 'number' ? all.slice(only, only + 1) : all
  for (const entry of picked) attach(name, host, entry, ctx)
  return () => {
    set.delete(host)
    hostCtx.delete(host)
    hostOnly.delete(host)
    for (const item of mounted.get(host) ?? []) teardown(item)
    mounted.delete(host)
    host.replaceChildren()
  }
}

/**
 * 往插槽里挂一样东西。返回撤销函数。
 *
 * 同一插槽的多个实现**按注册顺序**追加，不是覆盖 —— 覆盖语义会让"后装的包把先装
 * 的挤掉"，而谁后装取决于加载顺序，那是个没人能预测的变量。
 */
export function register(
  name: string,
  mount: Mount,
  owner = 'pack',
  options: RegisterOptions = {},
): () => void {
  if (typeof name !== 'string' || name === '') {
    throw new Error('slots.register: 插槽名必须是非空字符串')
  }
  if (typeof mount !== 'function') {
    throw new Error(`slots.register: ${name} 的挂载函数必须是函数`)
  }
  const entry: Entry = { mount, owner, label: options.label, scope: options.scope }
  const list = registry.get(name) ?? []
  list.push(entry)
  registry.set(name, list)
  announce(name)
  // 已经挂着的容器补挂上这一条 —— 但**只挂给看得见它的容器**。
  //
  // 这里以前无条件 attach，绕过了按会话/包的过滤：先挂容器、后注册包时，
  // "这个对话没启用这个包"就拦不住了（实测就是这样漏的）。
  // `only` 同理必须认：设置页每个包分区一个容器（`<Slot only={n}>`），序号按
  // 过滤后的**注册顺序**算 —— 索引 = 这条 entry 在 visible 列表里的位置。
  for (const host of hosts.get(name) ?? []) {
    const ctx = hostCtx.get(host)
    if (!scoped(entry, ctx?.session, ctx?.packs)) continue
    const only = hostOnly.get(host)
    if (typeof only === 'number') {
      // 只有"这条在**这个容器的上下文**里可见列表中的位置 == only"才挂。
      // 上下文（会话/包）与容器绑定，所以重算一次这个容器的可见列表。
      const forHost = visible(name, ctx?.session, ctx?.packs)
      if (forHost[only] !== entry) continue
    }
    attach(name, host, entry, ctx)
  }
  return () => {
    const current = registry.get(name) ?? []
    const at = current.indexOf(entry)
    if (at >= 0) current.splice(at, 1)
    // 撤销不只是把它从贡献表里划掉：已经挂进容器的也要拆下来，否则点一次
    // "撤销"界面上什么都没变（节点还在），下次再 register 又叠一份。
    for (const host of hosts.get(name) ?? []) {
      const list = mounted.get(host) ?? []
      const keep: Mounted[] = []
      for (const item of list) {
        if (item.entry === entry) teardown(item)
        else keep.push(item)
      }
      mounted.set(host, keep)
    }
    announce(name)
  }
}

/** 撤掉某个 owner 挂的全部东西（卸载一个包时用）。 */
export function unregister(owner: string): number {
  let removed = 0
  const dropped = new Set<Entry>()
  const touched = new Set<string>()
  for (const [name, list] of registry) {
    for (let index = list.length - 1; index >= 0; index -= 1) {
      if (list[index].owner === owner) {
        dropped.add(list[index])
        list.splice(index, 1)
        removed += 1
        touched.add(name)
      }
    }
    if (list.length === 0) registry.delete(name)
  }
  // 同理：贡献表里删掉不等于界面上没了。挂进容器的那些一并拆掉，
  // 否则"停用一个包"之后它的面板/按钮还在原处。
  if (dropped.size > 0) {
    for (const set of hosts.values()) {
      for (const host of set) {
        const list = mounted.get(host) ?? []
        const keep: Mounted[] = []
        for (const item of list) {
          if (dropped.has(item.entry)) teardown(item)
          else keep.push(item)
        }
        mounted.set(host, keep)
      }
    }
  }
  for (const name of touched) announce(name)
  return removed
}

/** 壳暴露给包的插槽名。写在这里是为了让"有哪些地方能插"只有一份清单。 */
export const NAMES = [
  'sidebar.header',
  'sidebar.footer',
  'composer.above',
  'composer.below',
  'main.above',
  'message.actions',
  'header.actions',
  'panel',
  // 设置页内容区末尾。包自己的配置项挂这里，不必等壳给它开分区。
  'settings.extra',
  // 包自己的一整个设置分区：壳按注册顺序给每个带 label 的注册生成一个导航项。
  'settings.section',
] as const

/** 某个插槽里每一条的显示名（没有名字的跳过，且只看对这个对话可见的）。 */
export function labelsOf(name: string, session?: string): string[] {
  const out: string[] = []
  for (const entry of visible(name, session)) {
    if (typeof entry.label === 'string' && entry.label !== '') out.push(entry.label)
  }
  return out
}

export function has(name: string, session?: string): boolean {
  return visible(name, session).length > 0
}

/** 每个插槽现在挂了几样东西。给设置面板和排错用。 */
export function counted(): Record<string, number> {
  const out: Record<string, number> = {}
  for (const [name, list] of registry) out[name] = list.length
  return out
}

// 壳的对外接口。包拿 `window.ngu` 就够了，不需要知道 React 存不存在。
declare global {
  interface Window {
    ngu?: {
      readonly version: string
      readonly slots: readonly string[]
      register: (name: string, mount: Mount, owner?: string, options?: RegisterOptions) => () => void
      unregister: (owner: string) => number
      has: (name: string) => boolean
    }
  }
}

if (typeof window !== 'undefined' && window.ngu === undefined) {
  window.ngu = {
    version: '0.1.0',
    slots: NAMES,
    register,
    unregister,
    has,
  }
}
