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
  const byId = new Map(messages.map((message) => [message.id, message]))
  const path: M[] = []
  let id = activeRootId(messages)
  while (id !== null) {
    const message = byId.get(id)
    if (!message) {
      break
    }
    path.push(message)
    byId.delete(id)
    id = message.selectedChildId ?? null
  }
  return path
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
    return [...messages.filter((message) => message.id !== id), target]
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
