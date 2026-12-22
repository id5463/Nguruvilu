/** 分支只用到 id 与这两个指针，故用结构约束，不复制 ChatMessage 的字段。 */
type Node = {
  id: string
  parentId?: string | null | undefined
  selectedChildId?: string | null | undefined
}

export type MessageVersions = { ids: string[]; index: number }

const NO_VERSIONS: MessageVersions = { ids: [], index: -1 }

/**
 * 没有任何分支链接的列表按线性处理（数组顺序即顺序，全部可见）。
 * 只看字符串值：`parentId: undefined` 这种占位字段不算分支，否则空指针会被当成多个根。
 */
const isBranchy = (messages: readonly Node[]): boolean =>
  messages.some(
    (message) =>
      typeof message.parentId === 'string' || typeof message.selectedChildId === 'string'
  )

/** 把线性列表补成单分支：父亲指向孩子，孩子回指父亲。 */
const link = <M extends Node>(messages: readonly M[]): M[] =>
  messages.map((message, index) => ({
    ...message,
    parentId: messages[index - 1]?.id ?? null,
    selectedChildId: messages[index + 1]?.id ?? null,
  }))

/**
 * 根没有父亲可以改指向，所以根的选择用数组顺序表达：最后一个根是当前根。
 * 新建分支追加在末尾，天然成为当前根；切换旧根时把它挪到末尾。
 */
const activeRootId = (messages: readonly Node[]): string | null =>
  messages.reduce<string | null>(
    (active, message) => (message.parentId == null ? message.id : active),
    null
  )

/** 展示与请求上下文共用的当前分支路径。 */
export const visible = <M extends Node>(messages: readonly M[]): M[] => {
  if (!isBranchy(messages)) {
    return [...messages]
  }
  const root = activeRootId(messages)
  // 窗口里一个根都没有 = 这一窗是"按 tail 取回来的后一段"，真正的头在窗口外。
  // 此时没法确定当前分支（根的选择是用数组顺序表达的，而根不在这一窗里），
  // 以前会一路 follow 不动就直接返回**空数组** —— 界面上整段对话凭空消失。
  // 老实退回数组顺序：看不到分支选择，但至少一条消息都不丢。
  if (root === null) {
    return [...messages]
  }
  const byId = new Map(messages.map((message) => [message.id, message]))
  const path: M[] = []
  let id: string | null = root
  while (id !== null) {
    const message = byId.get(id)
    if (!message) {
      // 指针指向这一窗里没有的节点（被 tail 切掉了，或列表本身不一致）：停下，
      // 别把已经收集到的路径丢掉。
      break
    }
    path.push(message)
    byId.delete(id)
    id = message.selectedChildId ?? null
  }
  // 一条都没走到（根不在、指针断在第一跳）等同于"这一窗看不出分支"，退回全量。
  return path.length > 0 ? path : [...messages]
}

/** 同父节点的兄弟版本，按创建顺序；根节点的兄弟是其它根。 */
export const versions = <M extends Node>(
  messages: readonly M[],
  id: string
): MessageVersions => {
  const target = messages.find((message) => message.id === id)
  if (!target) {
    return NO_VERSIONS
  }
  if (!isBranchy(messages)) {
    return { ids: [id], index: 0 }
  }
  const parentId = target.parentId ?? null
  const ids = messages
    .filter((message) => (message.parentId ?? null) === parentId)
    .map((message) => message.id)
  return { ids, index: ids.indexOf(id) }
}

/** 只允许切到当前路径上某节点的兄弟版本，否则原样返回。 */
export const select = <M extends Node>(messages: M[], id: string): M[] => {
  if (!isBranchy(messages)) {
    return messages
  }
  const target = messages.find((message) => message.id === id)
  const parentId = target?.parentId ?? null
  if (!target || !visible(messages).some((message) => (message.parentId ?? null) === parentId)) {
    return messages
  }
  if (parentId === null) {
    if (activeRootId(messages) === id) {
      return messages
    }
    // 根之间没有指针，只能靠数组顺序表达"哪个根是当前的"（最后一个）。把选中的根
    // 挪到末尾。以前这里 `filter(id !== id)` 后直接 append 的 target —— 但 target 是
    // `messages.find` 拿到的**原对象引用**，所以"挪到末尾"这一步会把原列表里的
    // 位置语义改掉，而如果是同一个对象在不同下标的重复（不该发生但可能）就会留下两份。
    // 现在按 id 精确剔除后再 append 一份克隆：即使输入里有重复 id，结果里也只有一份。
    return [...messages.filter((message) => message.id !== id), { ...target }]
  }
  return messages.map((message) =>
    message.id === parentId ? { ...message, selectedChildId: id } : message
  )
}

/** 新消息挂在 parentId 下并选中新分支；原节点与它已有的对话不变。 */
export const branch = <M extends Node>(
  messages: M[],
  parentId: string | null,
  newOnes: M[]
): M[] => {
  const base = isBranchy(messages) ? messages : link(messages)
  const first = newOnes[0]
  if (!first) {
    return base
  }
  return [
    ...base.map((message) =>
      message.id === parentId ? { ...message, selectedChildId: first.id } : message
    ),
    ...newOnes.map((message, index) => ({
      ...message,
      parentId: newOnes[index - 1]?.id ?? parentId,
      selectedChildId: newOnes[index + 1]?.id ?? null,
    })),
  ]
}
