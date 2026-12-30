// Markdown 的**解析**部分（纯函数，不碰 React / DOM / KaTeX）。
// 为什么单独一个文件：这些判定（公式定界符、围栏代码块、表格切分、链接协议白名单）是
// 最容易出错、也最需要回归用例的地方；抽出来以后可以脱离浏览器直接用 node 跑用例，
// 渲染部分留在 Markdown.tsx 里只负责把 Block 变成节点。

export type Align = 'left' | 'center' | 'right'
export type Item = { depth: number; ordered: boolean; start: number; text: string }
export type Group = { depth: number; ordered: boolean; start: number; items: Item[] }
export type Block = { t: 'code'; lang: string; code: string } | { t: 'h'; level: number; text: string } | { t: 'p'; text: string }
  | { t: 'hr' } | { t: 'list'; items: Item[] } | { t: 'table'; head: string[]; align: Align[]; rows: string[][] }
  | { t: 'math'; tex: string; display: boolean } | { t: 'quote'; blocks: Block[] }

export const FENCE = /^\s{0,3}(`{3,}|~{3,})\s*(\S*)/
export const HEADING = /^\s{0,3}(#{1,6})\s+(.*?)\s*#*\s*$/
export const HR = /^\s{0,3}(?:(?:-\s*){3,}|(?:\*\s*){3,}|(?:_\s*){3,})$/
export const ITEM = /^(\s*)(?:[-*+]|(\d{1,9})[.)])\s+(.*)$/
export const SEP = /^\s*\|?\s*:?-+:?\s*(?:\|\s*:?-+:?\s*)*\|?\s*$/
export const LINK = /^\[([^\]]*)\]\(\s*([^\s()]*(?:\([^()\s]*\)[^\s()]*)*)\s*\)/
export const ESCAPABLE = /[\\`*_{}\[\]()#+\-.!>|~$]/
// 块级 LaTeX：行首 `$$`（可跨多行到 `$$`）或 `\[` … `\]`（常见于 ChatGPT/LaTeX 输出）。
export const MATH_DOLLAR = /^\s{0,3}\$\$/
export const MATH_BRACKET = /^\s{0,3}\\\[/
// 引用块。以前没做，`> 引用` 会原样露出一行 "> 引用"。
export const QUOTE = /^\s{0,3}>/

export const startsBlock = (l: string) => FENCE.test(l) || HEADING.test(l) || HR.test(l) || ITEM.test(l)
  || MATH_DOLLAR.test(l) || MATH_BRACKET.test(l) || QUOTE.test(l)

/** 找 needle，但跳过被奇数个反斜杠转义的那些（TeX 里 `\\` 是换行，`\$` 是字面美元）。 */
function indexOfUnescaped(s: string, needle: string, from = 0): number {
  for (let at = s.indexOf(needle, from); at >= 0; at = s.indexOf(needle, at + 1)) {
    let b = 0
    while (at - 1 - b >= 0 && s[at - 1 - b] === '\\') b++
    if (b % 2 === 0) return at
  }
  return -1
}

/**
 * 把 `$$…$$` / `\[…\]` 夹住的整段数学文本收成一个块；没闭合返回 null（当普通段落处理）。
 *
 * `out.eof`：扫描是否一直跑到了输入末尾都没找到闭合。
 * 为什么要报这个 —— 见 `ParseState.openIdx`：`$$` 是块解析里**唯一会向前看**的语法，
 * 一个没闭合的 `$$` 先被当成段落，等后面的 `$$` 到了它会回头把中间那些块全吞掉。
 */
export function mathBlock(L: string[], i: number, out?: { eof: boolean }): { block: Block; next: number } | null {
  const line = L[i]
  const display = MATH_DOLLAR.test(line)
  const open = display ? '$$' : '\\['
  const close = display ? '$$' : '\\]'
  const start = line.indexOf(open)
  const rest = line.slice(start + open.length)
  const same = indexOfUnescaped(rest, close)
  if (same >= 0) {
    // 闭合定界符后面还有正文：别在这儿收块 —— 收了就把后半句吞掉了。
    // 退回段落分支，inline 的 matchInlineMath 认得 `$$x$$` 并会把后面的文字照样画出来。
    if (rest.slice(same + close.length).trim() !== '') return null
    const tex = rest.slice(0, same)
    if (tex.trim() === '') return null
    return { block: { t: 'math', tex, display: true }, next: i + 1 }
  }
  const body: string[] = rest.trim() === '' ? [] : [rest]
  for (let j = i + 1; j < L.length; j++) {
    const at = indexOfUnescaped(L[j], close)
    if (at >= 0) {
      // 同上：`\]` 后面紧跟正文时交给 inline，避免丢字。
      if (L[j].slice(at + close.length).trim() !== '') return null
      const before = L[j].slice(0, at)
      if (before.trim() !== '') body.push(before)
      if (body.join('').trim() === '') return null
      return { block: { t: 'math', tex: body.join('\n'), display: true }, next: j + 1 }
    }
    body.push(L[j])
  }
  // 扫到输入末尾也没闭合：这个 `$$` 有可能在后续 delta 里被补上闭合，届时它会吞掉后面的块。
  if (out) out.eof = true
  return null
}

/** 表格切分：`\|` 是转义竖线；公式里的 `|`（绝对值 `$|x|$`）不是列分隔符。 */
export function cells(line: string): string[] {
  let s = line.trim()
  if (s.startsWith('|')) s = s.slice(1)
  if (s.endsWith('|') && !s.endsWith('\\|')) s = s.slice(0, -1)
  const out: string[] = []
  let cur = ''
  for (let i = 0; i < s.length; i++) {
    const c = s[i]
    const m = (c === '$' || c === '\\') ? matchInlineMath(s, i) : null
    if (m) { cur += s.slice(i, m.next); i = m.next - 1; continue }
    if (c === '\\' && s[i + 1] === '|') { cur += '|'; i++; continue }
    if (c === '|') { out.push(cur.trim()); cur = ''; continue }
    cur += c
  }
  out.push(cur.trim())
  return out
}

export type MathHit = { tex: string; display: boolean; next: number }

/** 行内代码跨度：` 开头的连续反引号，闭合必须是**等长**的一段，不能被更长的段骗到。
 *  内容原样返回（除了两端各一个空格的美化，只在内容不是纯空格时做）；`\` 与实体在代码里不转义。 */
export function matchCodeSpan(text: string, i: number): { raw: string; next: number } | null {
  if (text[i] !== '`') return null
  let n = 0
  while (text[i + n] === '`') n++
  let j = i + n
  while (j < text.length) {
    if (text[j] === '`') {
      let m = 0
      while (text[j + m] === '`') m++
      if (m === n) {
        let raw = text.slice(i + n, j)
        if (raw.length > 2 && raw.startsWith(' ') && raw.endsWith(' ') && raw.trim() !== '') raw = raw.slice(1, -1)
        // 空跨度（`` ``）不生成 <code>：画出来是个空框，还不如把反引号留在正文里。
        if (raw === '') return null
        return { raw, next: j + m }
      }
      j += m
      continue
    }
    j++
  }
  return null
}

const isAlnum = (c: string | undefined) => c !== undefined && /[A-Za-z0-9]/.test(c)

/**
 * 从 text[i] 开始认一个行内公式；不是公式返回 null（调用方就按普通文本画）。
 * 支持 `$$…$$` / `\[…\]`（display）与 `$…$` / `\(…\)`（inline）。
 *
 * 判定的重点全在**不误判**：
 * - `$` 后面紧跟空白不算公式（`$ x$` 是钱 / 散落的美元符号）。
 * - `$…$` 不跨行；闭合 `$` 前面不能是空白（`price $5 - $6` 那类），后面不能紧跟字母数字。
 *   后面这条同时挡住 `$5 … $6`（原来只挡了数字，`$HOME$PATH` / `echo $x$y` 仍会误判成公式）
 *   和 `价格 $5-$10`。
 * - 扫描闭合 `$` 时跳过 `\$`（人在公式里写美元符号时要转义），也跳过 `\\` 这种 TeX 转义，
 *   否则 `$a \\ b$` 里的反斜杠会被当成转义符吃掉。
 * - 空内容（`$$$$`、`$ $`）不当公式，避免给 KaTeX 递空串。
 */
export function matchInlineMath(text: string, i: number): MathHit | null {
  const c = text[i]
  if (c === '\\') {
    const d = text[i + 1]
    if (d !== '(' && d !== '[') return null
    const close = d === '(' ? '\\)' : '\\]'
    const end = text.indexOf(close, i + 2)
    if (end <= i + 2) return null
    const tex = text.slice(i + 2, end)
    if (tex.trim() === '') return null
    return { tex, display: d === '[', next: end + 2 }
  }
  if (c !== '$') return null
  if (text[i + 1] === '$') {
    const at = indexOfUnescaped(text, '$$', i + 2)
    if (at <= i + 2) return null
    const tex = text.slice(i + 2, at)
    if (tex.trim() === '') return null
    return { tex, display: true, next: at + 2 }
  }
  const after = text[i + 1]
  if (after === undefined || /\s/.test(after)) return null
  const lineEnd = text.indexOf('\n', i + 1)
  const stop = lineEnd < 0 ? text.length : lineEnd
  let j = i + 1
  while (j < stop) {
    if (text[j] === '\\') { j += 2; continue }
    if (text[j] === '$') break
    j++
  }
  if (j >= stop || j === i + 1) return null
  const tex = text.slice(i + 1, j)
  if (/\s$/.test(tex)) return null
  if (isAlnum(text[j + 1])) return null
  if (tex.trim() === '') return null
  return { tex, display: false, next: j + 1 }
}

/**
 * href 是这里唯一能把外部字符串变成"点了去别处"的地方，所以判定用**白名单**（不是黑名单）：
 * 只放行 http / https / mailto / tel + 相对路径 + `#fragment`，其余（`javascript:`、`data:`、
 * `vbscript:`、`file:`、`blob:`、`about:`…）一律降级成纯文字，不进 DOM。
 *
 * 为什么不能继续用黑名单：黑名单只认协议名的字面拼写，而浏览器拿到的 href 是"解完实体、
 * 扔掉控制字符"之后的样子 —— `&#106;avascript:`、`jav&#x61;script:`、`javascript&#58;`、
 * `&#106&#97;vascript:`、`java\tscript:` 都不在字面黑名单里，但到浏览器手上仍然是 `javascript:`。
 * 所以判定按固定顺序分三步（顺序不能换）：
 *   1. `decodeEntities`：数字实体（`&#106;` / `&#x6a;`，分号可缺）与几个常见命名实体解成字面字符，
 *      最多三轮，挡住 `&amp;#106;` 这种二次编码；
 *   2. 扔掉空白与控制字符（`java\tscript:` 会被浏览器当 `javascript:` 执行）；
 *   3. 取 `:` 之前那段小写后比白名单（`: `之前若已出现 `/`/`?`/`#`，这个 `:` 属于路径/查询串，
 *      仍是相对路径）。只有 scheme 小写做比较，写进 href 的保持原样大小写 —— 路径区分大小写。
 */
const NAMED_ENTITIES: Record<string, string> = {
  colon: ':', tab: '\t', newline: '\n', sol: '/', bsol: '\\', num: '#', semi: ';',
  amp: '&', lt: '<', gt: '>', quot: '"', apos: "'", nbsp: '\u00a0', lpar: '(', rpar: ')',
}
// 数字实体后面跟字母时浏览器也认（`&#106avascript:`），所以分号是可选的；
// 命名实体要求分号（否则 `&colon` 这类普通文本会被误吃）。
const ENTITY = /&(?:#(\d{1,7});?|#[xX]([0-9a-fA-F]{1,6});?|([A-Za-z][A-Za-z0-9]{1,31});)/g

/** 解 HTML 实体。只覆盖"能把非字母/控制字符塞进 scheme 位置"的那批，不是通用 HTML 解码器。 */
export function decodeEntities(s: string): string {
  let cur = s
  // 三轮足够：`&amp;#106;` → `&#106;` → `j`。再多轮对安全面没有新增收益，却要防死循环。
  for (let pass = 0; pass < 3; pass++) {
    let changed = false
    const next = cur.replace(ENTITY, (m, dec: string | undefined, hex: string | undefined, name: string | undefined) => {
      if (dec !== undefined || hex !== undefined) {
        const cp = dec !== undefined ? Number(dec) : parseInt(hex as string, 16)
        // U+0000 与越界码点解成空串：它们只会被浏览器扔掉，留着反而把 scheme 拼回原样。
        changed = true
        if (!Number.isFinite(cp) || cp <= 0 || cp > 0x10ffff) return ''
        return String.fromCodePoint(cp)
      }
      const rep = NAMED_ENTITIES[(name as string).toLowerCase()]
      if (rep === undefined) return m
      changed = true
      return rep
    })
    cur = next
    if (!changed) break
  }
  return cur
}

export const cleanHref = (url: string) => decodeEntities(url).trim().replace(/[\u0000-\u0020\u007f]/g, '')

const OK_SCHEMES = new Set(['http', 'https', 'mailto', 'tel'])
export function hrefOk(url: string): boolean {
  const u = cleanHref(url)
  if (u === '') return false
  if (u.startsWith('#')) return true      // 页内锚点，没有协议成分
  const colon = u.indexOf(':')
  if (colon < 0) return true               // 没有 `:` → 只能是相对路径/查询串
  // `:` 之前已经有 `/`、`?`、`#`：这个冒号是路径或查询串里的一部分（`docs/a:b`、`?x=a:b`）。
  if (/[/?#]/.test(u.slice(0, colon))) return true
  return OK_SCHEMES.has(u.slice(0, colon).toLowerCase())
}

/** 语言标签只留安全字符：info string 里的怪字符不该变成额外的 class 名（顺带挡引号/空格注入）。 */
export function codeClass(lang: string): string | undefined {
  const safe = lang.replace(/[^A-Za-z0-9_+#.-]/g, '')
  return safe === '' ? undefined : 'language-' + safe
}

const QUOTE_DEPTH = 4

/** 每行在 src 里的起始字符偏移（增量解析要靠它把"最后一块"的起点切出来）。 */
function lineOffsets(L: string[]): number[] {
  const o = new Array<number>(L.length)
  let at = 0
  for (let i = 0; i < L.length; i++) { o[i] = at; at += L[i].length + 1 }
  return o
}

/**
 * 跑一遍块解析。`starts` 非空时把每个**顶层**块的起始字符偏移追加进去。
 * 偏移只在顶层收集：引用块内部是递归解析出来的子块，行号跟原文对不上，
 * 而增量解析只需要"最后一个顶层块从哪开始"。
 *
 * `open` 非空时回收"**还没定型**的顶层块下标"：目前只有一种 —— 行首的 `$$` / `\[`
 * 扫到输入末尾都没闭合（`mathBlock` 报 `eof`）。它现在是个普通段落，但后面再来一个
 * 闭合定界符时，`mathBlock` 会**回头**把夹在中间的所有块吞成一个公式块。
 * 增量解析必须从它开始重解析，否则会把已经定型的块当成死的沿用下去（实测会与
 * `parseBlocks` 不一致：文本 `$$\nA\n\n正文\n\n$$` 中途每个 delta 都不一样）。
 * 别的块（围栏、列表、表格、引用）都只看自己那一行和下面已到的行，不会回头。
 */
function parseCore(src: string, depth: number, starts: number[] | null, open?: { idx: number }): Block[] {
  const L = src.replace(/\r\n?/g, '\n').split('\n')
  const offs = starts ? lineOffsets(L) : null
  const out: Block[] = []
  // 复用一个探针对象：每个顶层块都新建一个的话，整篇解析 2 505 个块就是 2 505 次分配。
  const probe = { eof: false }
  for (let i = 0; i < L.length; ) {
    // 顶层块的起点（字符偏移）。增量解析靠它知道"从哪儿开始重解析尾段"。
    const at = offs ? offs[i] : 0
    const push = (b: Block) => { if (starts) starts.push(at); out.push(b) }
    const f = FENCE.exec(L[i]), h = HEADING.exec(L[i])
    probe.eof = false
    const mb = (MATH_DOLLAR.test(L[i]) || MATH_BRACKET.test(L[i])) ? mathBlock(L, i, probe) : null
    if (!L[i].trim()) i++
    else if (f) {
      const close = new RegExp('^\\s{0,3}' + f[1][0] + '{' + f[1].length + ',}\\s*$')
      const code: string[] = []
      for (i++; i < L.length && !close.test(L[i]); i++) code.push(L[i])
      // 围栏到流末尾都没闭合时，剩下的行继续当代码：流式输出正打到一半的代码块里时，
      // 这样它一直待在代码框里，不会先在段落里闪一下再整体跳进代码框（"保持占位不闪"）。
      // 内容一个字都不丢；等闭合围栏到了，切块边界自然稳定。
      push({ t: 'code', lang: f[2], code: code.join('\n') })
      i++
    } else if (mb) { push(mb.block); i = mb.next }
    else if (h) { push({ t: 'h', level: h[1].length, text: h[2] }); i++ }
    else if (HR.test(L[i])) { push({ t: 'hr' }); i++ }
    else if (QUOTE.test(L[i])) {
      const inner: string[] = []
      for (; i < L.length && QUOTE.test(L[i]); i++) inner.push(L[i].replace(/^\s{0,3}>[ \t]?/, ''))
      // 递归有深度上限：引用套引用是合法输入，但深到几十层只是恶意/损坏的数据。
      push({
        t: 'quote',
        blocks: depth < QUOTE_DEPTH ? parseBlocks(inner.join('\n'), depth + 1) : inner.map((text) => ({ t: 'p', text })),
      })
    } else if (L[i].includes('|') && SEP.test(L[i + 1] ?? '')) {
      const head = cells(L[i])
      const align = cells(L[i + 1]).map((s): Align => (/^:-+:$/.test(s) ? 'center' : /-:$/.test(s) ? 'right' : 'left'))
      const rows: string[][] = []
      for (i += 2; i < L.length && L[i].trim() && L[i].includes('|'); i++) rows.push(cells(L[i]))
      push({ t: 'table', head, align, rows })
    } else if (ITEM.test(L[i])) {
      const items: Item[] = []
      for (; i < L.length; i++) {
        const m = ITEM.exec(L[i])
        // 缩进按两空格折一层；tab 先摊平成两格，否则一份 tab 缩进的列表会全挤在顶层。
        if (m) items.push({ depth: Math.min(6, Math.floor(m[1].replace(/\t/g, '  ').length / 2)), ordered: !!m[2], start: Number(m[2] ?? 1), text: m[3] })
        else if (!L[i].trim() && ITEM.test(L[i + 1] ?? '')) continue
        else if (L[i].trim() && /^\s{2,}/.test(L[i])) items[items.length - 1].text += ' ' + L[i].trim()
        else break
      }
      push({ t: 'list', items })
    } else {
      const p: string[] = []
      do p.push(L[i++].trim())
      while (i < L.length && L[i].trim() && !startsBlock(L[i]))
      push({ t: 'p', text: p.join('\n') })
    }
    // 这个块没定型（未闭合的 `$$` 扫到了末尾）：记下它，增量解析必须从这里重解析。
    if (probe.eof && open) open.idx = open.idx < 0 ? out.length - 1 : Math.min(open.idx, out.length - 1)
  }
  return out
}

/** 整篇解析（不收集偏移；递归解析引用块内部也走这条路）。 */
export function parseBlocks(src: string, depth = 0): Block[] {
  return parseCore(src, depth, null)
}

/** 增量解析的状态：正文（已归一化）、块数组、每个顶层块在正文里的起始字符偏移。 */
export type ParseState = {
  text: string
  blocks: Block[]
  starts: number[]
  /** 还没定型的顶层块下标（-1 = 全部定型）。见 `parseCore` 的 `open` 参数。 */
  openIdx: number
}

function fullParse(norm: string): ParseState {
  const starts: number[] = []
  const open = { idx: -1 }
  const blocks = parseCore(norm, 0, starts, open)
  return { text: norm, blocks, starts, openIdx: open.idx }
}

/**
 * `norm` 是否只是在 `prev` 后面**追尾**（增量路径的判据）。
 *
 * 为什么不用 `norm.startsWith(prev)`：实测 60KB × 200 个 delta，`startsWith` 自己就要
 * 21.5 ms（占增量耗时的 22%），因为每次都要把 60 KB 的旧文本整篇比一遍。这里换个顺序：
 * 1) 长度先筛（文本变短 / 等长时内容必须字字相同）；
 * 2) 先比 `prev` 的**尾 64 字符**在新文本同一位置的那一段 —— 被编辑过的输入几乎都在这一步就被否掉，
 *    只读了 64 字节；
 * 3) 通过尾巴之后，再比剩下的前段（一次 memcmp 级别的大块比较，实测 200 delta 共 5.5 ms）。
 *
 * 第 3 步不是多余的保险：只比尾 64 字符会让"中间某处被改了一刀、尾巴恰好没动"的输入
 * 误走增量路径，而增量路径假定前缀一字未改 —— 那时结果会和 `parseBlocks` 不一致。
 * 增量的铁律是"只允许加速，不允许改变结果"，所以尾巴只是快速否定的闸门，不是判据本身。
 */
function appendOnly(prev: string, norm: string): boolean {
  const n = norm.length, p = prev.length
  if (n < p) return false
  if (n === p) return norm === prev
  if (p === 0) return true
  const k = p < 64 ? p : 64
  const cut = p - k
  if (norm.slice(cut, p) !== prev.slice(cut)) return false
  return cut === 0 || norm.slice(0, cut) === prev.slice(0, cut)
}

/**
 * 流式增量解析：`parseBlocks` 每个 delta 重跑整篇是 O(n²)（60KB 一条回答累计 2.3 s）。
 * 但"只追加"的前提下，只有**最后一个顶层块**还可能变 —— 前一个块的结束是由尾块首行的
 * 内容决定的（空行 / startsBlock / 不是列表项），而那一行一字未改，所以那些边界不会动。
 * 于是从上一个尾块的起始偏移开始重解析尾段，前面的块直接整块沿用（连对象引用都不换）。
 *
 * 任何"不是纯追加"的情况（文本变短、前面被改动、第一次解析）一律退回整篇重解析：
 * 增量只允许是加速，不允许改变结果。结果与 `parseBlocks(src)` 逐块等价。
 */
export function parseIncremental(state: ParseState | null, src: string): ParseState {
  // CRLF 归一化：文本里没有 `\r` 时 `replace` 的返回值就是原串，但正则扫描本身要把整篇
  // 60KB 扫一遍再复制一份（实测 60KB × 200 delta = 24 ms，占增量总耗时的 16%）。
  // 先用 indexOf 探一下能不能整趟跳过 —— 流式回答的 delta 几乎都进这条路。
  const norm = src.indexOf('\r') < 0 ? src : src.replace(/\r\n?/g, '\n')
  if (state && state.text === norm) return state
  if (!state || state.blocks.length === 0 || !appendOnly(state.text, norm)) return fullParse(norm)
  const last = state.blocks.length - 1
  // 切点必须选在"首行已经换行结束"的块上 —— 而且要看**旧文本**里那一行结束了没有。
  // 为什么：前一块会不会把尾块首行并进去，只取决于那一行的内容；行还没结束时它在长
  // （旧文本尾部是独立的 `-`，整篇解析把它当普通段落；再来一个 `- 第三条…` 它就成列表项、
  // 并进前一个列表 —— 这时从旧尾块起点重解析只会得到"两个列表"，与整篇解析不一致）。
  // 首行已经在旧文本里结束的块，它的类型与"是否与上一块合并"都固定了，切在它前面才安全。
  let prefix = last
  if (state.text.indexOf('\n', state.starts[last]) < 0) prefix = last > 0 ? last - 1 : 0
  // 还有一类"没定型"的块：未闭合的 `$$` / `\[`（state.openIdx）。它会回头吞掉夹在中间
  // 的所有块，所以切点必须退到它前面 —— 否则那些已经"定型"的块会被当成死的沿用下去。
  // 这也是改前实打实错的地方：`$$\nA\n\n正文\n\n$$` 这类输入中途每一步都与整篇解析不同。
  if (state.openIdx >= 0 && state.openIdx < prefix) prefix = state.openIdx
  const from = state.starts[prefix] ?? 0
  const tailStarts: number[] = []
  const tailOpen = { idx: -1 }
  const tail = parseCore(norm.slice(from), 0, tailStarts, tailOpen)
  // **只对尾段跑 reuseBlocks**。前缀那些块本来就是上一轮的同一批对象引用（`a === b` 早退），
  // 但 `reuseBlocks(prev, prev.slice(0,prefix).concat(tail))` 仍会把 2 505 个块全扫一遍
  // （60KB 实测占总耗时的 26%~66%）。前缀直接整段沿用、不比对，比对只发生在尾段上。
  // 等价性：reuseBlocks 是按**下标**对齐 prev 的（fresh[i] ← prev[i]），把 prev 同样从
  // prefix 起切片后，尾段第 i 个块对上的还是同一个 prev[prefix+i]，结果逐块相同。
  const blocks = prefix === 0
    ? reuseBlocks(state.blocks, tail)
    : state.blocks.slice(0, prefix).concat(reuseBlocks(state.blocks.slice(prefix), tail))
  const starts = state.starts.slice(0, prefix).concat(tailStarts.map((s) => s + from))
  // 尾段里没定型的块折算回整篇的下标；前缀里那个（如果它就是没定型的那块）就是 prefix。
  const openIdx = tailOpen.idx < 0 ? -1 : prefix + tailOpen.idx
  return { text: norm, blocks, starts, openIdx }
}

/** 两个块在渲染上是否完全等价（用来复用上一次的块对象）。 */
export function sameBlock(a: Block, b: Block): boolean {
  if (a === b) return true
  if (a.t !== b.t) return false
  switch (a.t) {
    case 'code': { const o = b as typeof a; return a.lang === o.lang && a.code === o.code }
    case 'h': { const o = b as typeof a; return a.level === o.level && a.text === o.text }
    case 'p': { const o = b as typeof a; return a.text === o.text }
    case 'hr': return true
    case 'math': { const o = b as typeof a; return a.display === o.display && a.tex === o.tex }
    case 'table': {
      const o = b as typeof a
      return a.head.length === o.head.length && a.head.every((c, k) => c === o.head[k])
        && a.align.length === o.align.length && a.align.every((c, k) => c === o.align[k])
        && a.rows.length === o.rows.length
        && a.rows.every((r, k) => r.length === o.rows[k].length && r.every((c, x) => c === o.rows[k][x]))
    }
    case 'list': {
      const o = b as typeof a
      return a.items.length === o.items.length
        && a.items.every((it, k) => it.depth === o.items[k].depth && it.ordered === o.items[k].ordered
          && it.start === o.items[k].start && it.text === o.items[k].text)
    }
    case 'quote': {
      const o = b as typeof a
      return a.blocks.length === o.blocks.length && a.blocks.every((c, k) => sameBlock(c, o.blocks[k]))
    }
  }
}

/**
 * 流式输出时每来一个 delta 整篇重解析，但**前面的块内容没变**。
 * 这里把内容等价的块换成上一次那个对象引用，让 `memo(BlockView)` 直接跳过它们 ——
 * 不然每来一个字，整条消息里所有段落/表格/KaTeX 公式都要重算并重新比对 DOM。
 */
export function reuseBlocks(prev: Block[], fresh: Block[]): Block[] {
  return fresh.map((b, i) => { const p = prev[i]; return p !== undefined && sameBlock(p, b) ? p : b })
}
