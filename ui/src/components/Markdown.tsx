import { memo, useCallback, useMemo, useState, type CSSProperties, type ReactNode } from 'react'
import katex from 'katex'
import { copyText } from '../services/clipboard'

// 组件目录约定不配 .module.css，所以样式走内联；颜色全取 app/theme.ts 写在 :root 上的变量，
// 兜底值是一套中性色板（只在变量缺席时生效）。
const S: Record<string, CSSProperties> = {
  root: { lineHeight: 1.65, wordBreak: 'break-word' },
  p: { margin: '0.5em 0' }, h: { margin: '0.9em 0 0.4em', lineHeight: 1.3, fontWeight: 600 },
  hr: { border: 0, borderTop: '1px solid var(--border, #e4e4e7)', margin: '1em 0' },
  a: { color: 'var(--accent, #2563eb)', textDecoration: 'underline', textUnderlineOffset: 2 },
  code: { background: 'var(--code-bg, #f4f4f5)', border: '1px solid var(--border, #e4e4e7)', borderRadius: 4, padding: '0.1em 0.35em', fontFamily: 'ui-monospace, SFMono-Regular, Menlo, Consolas, monospace', fontSize: '0.9em' },
  pre: { margin: '0.6em 0', background: 'var(--code-bg, #f4f4f5)', border: '1px solid var(--border, #e4e4e7)', borderRadius: 8, overflow: 'hidden' },
  head: { display: 'flex', alignItems: 'center', justifyContent: 'space-between', gap: 8, padding: '3px 8px', borderBottom: '1px solid var(--border, #e4e4e7)', color: 'var(--muted, #71717a)', fontSize: 12 },
  body: { margin: 0, padding: '10px 12px', overflowX: 'auto', fontFamily: 'ui-monospace, SFMono-Regular, Menlo, Consolas, monospace', fontSize: '0.85em', lineHeight: 1.55, tabSize: 4 },
  copy: { font: 'inherit', color: 'inherit', background: 'transparent', border: '1px solid var(--border, #e4e4e7)', borderRadius: 6, padding: '1px 8px', cursor: 'pointer' },
  list: { margin: '0.4em 0', paddingLeft: '1.5em' },
  table: { borderCollapse: 'collapse', fontSize: '0.95em', margin: '0.6em 0' }, cell: { border: '1px solid var(--border, #e4e4e7)', padding: '4px 10px' },
  // KaTeX 的行内公式自带 display:inline-block，不需要额外外边距；块级公式横向可滚（宽矩阵/长推导）。
  mathInline: { display: 'inline', padding: '0 0.05em' },
  mathBlock: { display: 'block', margin: '0.7em 0', overflowX: 'auto', overflowY: 'hidden', maxWidth: '100%' },
}

const H_SIZE = ['', '1.5em', '1.3em', '1.15em', '1.05em', '1em', '0.95em']; type Align = 'left' | 'center' | 'right'
type Item = { depth: number; ordered: boolean; start: number; text: string }
type Group = { depth: number; ordered: boolean; start: number; items: Item[] }
type Block = { t: 'code'; lang: string; code: string } | { t: 'h'; level: number; text: string } | { t: 'p'; text: string }
  | { t: 'hr' } | { t: 'list'; items: Item[] } | { t: 'table'; head: string[]; align: Align[]; rows: string[][] }
  | { t: 'math'; tex: string; display: boolean }

const FENCE = /^\s{0,3}(`{3,}|~{3,})\s*(\S*)/
const HEADING = /^\s{0,3}(#{1,6})\s+(.*?)\s*#*\s*$/
const HR = /^\s{0,3}(?:(?:-\s*){3,}|(?:\*\s*){3,}|(?:_\s*){3,})$/
const ITEM = /^(\s*)(?:[-*+]|(\d{1,9})[.)])\s+(.*)$/
const SEP = /^\s*\|?\s*:?-+:?\s*(?:\|\s*:?-+:?\s*)*\|?\s*$/
const LINK = /^\[([^\]]*)\]\(\s*([^\s()]*(?:\([^()\s]*\)[^\s()]*)*)\s*\)/
const ESCAPABLE = /[\\`*_{}\[\]()#+\-.!>|~$]/
// 块级 LaTeX：行首 `$$`（可跨多行到 `$$`）或 `\[` … `\]`（常见于 ChatGPT/LaTeX 输出）。
const MATH_DOLLAR = /^\s{0,3}\$\$/
const MATH_BRACKET = /^\s{0,3}\\\[/
const startsBlock = (l: string) => FENCE.test(l) || HEADING.test(l) || HR.test(l) || ITEM.test(l)
  || MATH_DOLLAR.test(l) || MATH_BRACKET.test(l)

/** 把 `$$…$$` / `\[…\]` 夹住的整段数学文本收成一个块；没闭合返回 null（当普通段落处理）。 */
function mathBlock(L: string[], i: number): { block: Block; next: number } | null {
  const line = L[i]
  const display = MATH_DOLLAR.test(line)
  const open = display ? '$$' : '\\['
  const close = display ? '$$' : '\\]'
  const start = line.indexOf(open)
  const rest = line.slice(start + open.length)
  const same = rest.indexOf(close)
  if (same >= 0) return { block: { t: 'math', tex: rest.slice(0, same), display: true }, next: i + 1 }
  const body: string[] = rest.trim() === '' ? [] : [rest]
  for (let j = i + 1; j < L.length; j++) {
    const at = L[j].indexOf(close)
    if (at >= 0) {
      const before = L[j].slice(0, at)
      if (before.trim() !== '') body.push(before)
      if (body.join('').trim() === '') return null
      return { block: { t: 'math', tex: body.join('\n'), display: true }, next: j + 1 }
    }
    body.push(L[j])
  }
  return null
}

function cells(line: string): string[] {
  let s = line.trim()
  if (s.startsWith('|')) s = s.slice(1)
  if (s.endsWith('|') && !s.endsWith('\\|')) s = s.slice(0, -1)
  return s.split(/(?<!\\)\|/).map((c) => c.replace(/\\\|/g, '|').trim())
}

function parse(src: string): Block[] {
  const L = src.replace(/\r\n?/g, '\n').split('\n')
  const out: Block[] = []
  for (let i = 0; i < L.length; ) {
    const f = FENCE.exec(L[i]), h = HEADING.exec(L[i])
    const mb = (MATH_DOLLAR.test(L[i]) || MATH_BRACKET.test(L[i])) ? mathBlock(L, i) : null
    if (!L[i].trim()) i++
    else if (f) {
      const close = new RegExp('^\\s{0,3}' + f[1][0] + '{' + f[1].length + ',}\\s*$')
      const code: string[] = []
      for (i++; i < L.length && !close.test(L[i]); i++) code.push(L[i])
      out.push({ t: 'code', lang: f[2], code: code.join('\n') })
      i++
    } else if (mb) { out.push(mb.block); i = mb.next }
    else if (h) { out.push({ t: 'h', level: h[1].length, text: h[2] }); i++ }
    else if (HR.test(L[i])) { out.push({ t: 'hr' }); i++ }
    else if (L[i].includes('|') && SEP.test(L[i + 1] ?? '')) {
      const head = cells(L[i])
      const align = cells(L[i + 1]).map((s): Align => (/^:-+:$/.test(s) ? 'center' : /-:$/.test(s) ? 'right' : 'left'))
      const rows: string[][] = []
      for (i += 2; i < L.length && L[i].trim() && L[i].includes('|'); i++) rows.push(cells(L[i]))
      out.push({ t: 'table', head, align, rows })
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
      out.push({ t: 'list', items })
    } else {
      const p: string[] = []
      do p.push(L[i++].trim())
      while (i < L.length && L[i].trim() && !startsBlock(L[i]))
      out.push({ t: 'p', text: p.join('\n') })
    }
  }
  return out
}

// KaTeX 输出的是 HTML 字符串（自带 MathML 供读屏/复制用）。trust 保持默认 false：
// \href / \htmlClass 这类会生成可点链接或任意属性的命令一律不执行；语法错误时
// throwOnError:false 让 KaTeX 把原始 TeX 标红显示，不会整条消息崩掉。
function MathTex({ tex, display }: { tex: string; display: boolean }) {
  const html = useMemo(() => {
    try {
      return katex.renderToString(tex, { displayMode: display, throwOnError: false, strict: 'ignore', trust: false })
    } catch {
      return ''
    }
  }, [tex, display])
  if (html === '') return <span>{display ? `$$${tex}$$` : `$${tex}$`}</span>
  return (
    <span
      className={display ? 'ngu-math ngu-math-block' : 'ngu-math'}
      style={display ? S.mathBlock : S.mathInline}
      // eslint-disable-next-line react/no-danger -- 来源是 KaTeX 的输出，trust:false 下不允许任意属性/链接
      dangerouslySetInnerHTML={{ __html: html }}
    />
  )
}

// href 是这里唯一能把外部字符串变成"点了去别处"的地方，所以只放行 http/https/mailto/相对路径；
// javascript:/data:/vbscript: 一律降级成纯文字，不进 DOM。
const hrefOk = (url: string) => !/^(javascript|vbscript|data|file):/i.test(url.trim().replace(/[\u0000-\u0020]/g, ''))

function inline(text: string, kp: string, depth = 0): ReactNode[] {
  const out: ReactNode[] = []
  let buf = '', i = 0, n = 0
  const key = () => kp + n++   // key 只用于消 React 的数组警告，编号本身没有语义
  const put = (node: ReactNode) => { if (buf) out.push(buf); buf = ''; out.push(node) }
  while (i < text.length) {
    const c = text[i]
    // LaTeX 行内/显示公式：\(…\)、\[…\]、$…$、$$…$$。
    // 必须在 `\` 转义与 `*`/`_` 强调之前认出来，否则 x_1、\frac 里的符号先被 markdown 吃掉。
    if (c === '\\' && (text[i + 1] === '(' || text[i + 1] === '[')) {
      const close = text[i + 1] === '(' ? '\\)' : '\\]'
      const end = text.indexOf(close, i + 2)
      if (end > i + 2) {
        put(<MathTex key={key()} tex={text.slice(i + 2, end)} display={text[i + 1] === '['} />)
        i = end + 2
        continue
      }
    }
    if (c === '$') {
      if (text[i + 1] === '$') {
        const end = text.indexOf('$$', i + 2)
        if (end > i + 2) {
          put(<MathTex key={key()} tex={text.slice(i + 2, end)} display />)
          i = end + 2
          continue
        }
      } else if (text[i + 1] !== undefined && !/\s/.test(text[i + 1] ?? '')) {
        // 行内 $…$：只认同一行内、两边不贴空白的闭合；闭合 $ 后面不能紧跟数字，
        // 否则 "$5 和 $10" 会被当成公式（典型货币误判）。
        const stop = text.indexOf('\n', i + 1) < 0 ? text.length : text.indexOf('\n', i + 1)
        let j = i + 1
        while (j < stop && text[j] !== '$') j++
        const tex = text.slice(i + 1, j)
        if (j < stop && j > i + 1 && !/\s$/.test(tex) && !/[0-9]/.test(text[j + 1] ?? '')) {
          put(<MathTex key={key()} tex={tex} display={false} />)
          i = j + 1
          continue
        }
      }
    }
    if (c === '\\' && ESCAPABLE.test(text[i + 1] ?? '')) { buf += text[i + 1]; i += 2; continue }
    if (c === '\n') { put(<br key={key()} />); i++; continue }
    if (c === '`') {
      const run = /^`+/.exec(text.slice(i))![0]
      const end = text.indexOf(run, i + run.length)
      if (end <= i + run.length) { buf += run; i += run.length; continue }
      const raw = text.slice(i + run.length, end)
      put(<code key={key()} style={S.code}>{/^ .* $/.test(raw) ? raw.slice(1, -1) : raw}</code>)
      i = end + run.length
      continue
    }
    if (c === '[') {
      const m = LINK.exec(text.slice(i))
      if (m) {
        const label = inline(m[1], key() + 't', depth + 1)
        put(hrefOk(m[2]) ? <a key={key()} href={m[2].trim()} target="_blank" rel="noopener noreferrer nofollow" style={S.a}>{label}</a>
          : <span key={key()}>{label}</span>)
        i += m[0].length
        continue
      }
    }
    if (c === '*' || c === '_') {
      const d = text[i + 1] === c ? c + c : c
      const body = text.slice(i + d.length, text.indexOf(d, i + d.length) >>> 0)
      // body 两头带空白时不认作强调（"2 * 3 * 4" 不该变斜体）；`_` 还要求左侧是词边界，
      // 否则 snake_case 会被吃掉半截。
      const ok = body && !/^\s/.test(body) && !/\s$/.test(body) && depth < 8
        && (c === '*' || !/[A-Za-z0-9]/.test(text[i - 1] ?? ''))
      if (ok) {
        const kids = inline(body, key() + 'i', depth + 1)
        put(d.length === 2 ? <strong key={key()}>{kids}</strong> : <em key={key()}>{kids}</em>)
        i += d.length * 2 + body.length
        continue
      }
    }
    buf += c
    i++
  }
  if (buf) out.push(buf)
  return out
}

function CodeBlock({ lang, code }: { lang: string; code: string }) {
  const [state, setState] = useState('')
  // 失败要明说：静默成功会让人以为粘贴板里是代码，实际是上一次的内容。
  const copy = useCallback(() => {
    const done = (ok: boolean) => (setState(ok ? '已复制' : '复制失败'), window.setTimeout(() => setState(''), 1500))
    // 走 copyText：http 访问时 navigator.clipboard 不可用，那里有 execCommand 兜底。
    void copyText(code).then(done)
  }, [code])
  return (
    <div style={S.pre}>
      <div style={S.head}>
        <span>{lang || 'text'}</span>
        <button type="button" onClick={copy} style={S.copy} aria-label="复制代码" title="复制代码">{state || '复制'}</button>
      </div>
      <pre style={S.body}><code>{code}</code></pre>
    </div>
  )
}

function BlockView({ b }: { b: Block }) {
  if (b.t === 'math') return <MathTex tex={b.tex} display={b.display} />
  if (b.t === 'code') return <CodeBlock lang={b.lang} code={b.code} />
  if (b.t === 'h') {
    const Tag = ('h' + b.level) as 'h1'
    return <Tag style={{ ...S.h, fontSize: H_SIZE[b.level] }}>{inline(b.text, 'h')}</Tag>
  }
  if (b.t === 'hr' || b.t === 'p') return b.t === 'hr' ? <hr style={S.hr} /> : <p style={S.p}>{inline(b.text, 'p')}</p>
  if (b.t === 'table') {
    const row = (cs: string[], r: string, T: 'th' | 'td') => cs.map((c, k) =>
      <T key={k} style={{ ...S.cell, textAlign: b.align[k] }}>{inline(c, r + k)}</T>)
    return (
      <div style={{ overflowX: 'auto' }}>
        <table style={S.table}>
          <thead><tr>{row(b.head, 'th', 'th')}</tr></thead>
          <tbody>{b.rows.map((cs, r) => <tr key={r}>{row(cs, 'td' + r + '.', 'td')}</tr>)}</tbody>
        </table>
      </div>
    )
  }
  // 不建列表树：连续同层项切成一组，depth 只换成缩进量。视觉与嵌套一致，代码少一半。
  const gs = b.items.reduce<Group[]>((acc, it) => {
    const last = acc[acc.length - 1]
    if (last?.depth === it.depth && last.ordered === it.ordered) last.items.push(it)
    else acc.push({ depth: it.depth, ordered: it.ordered, start: it.start, items: [it] })
    return acc
  }, [])
  return (
    <>
      {gs.map((g, gi) => {
        const Tag = (g.ordered ? 'ol' : 'ul') as 'ol'
        return (
          <Tag key={gi} style={{ ...S.list, marginLeft: g.depth * 1.2 + 'em' }} {...(g.ordered ? { start: g.start } : {})}>
            {g.items.map((it, k) => <li key={k}>{inline(it.text, 'l' + gi + '.' + k)}</li>)}
          </Tag>
        )
      })}
    </>
  )
}

export const Markdown = memo(function Markdown({ text }: { text: string }) {
  const blocks = useMemo(() => parse(text ?? ''), [text])
  return <div style={S.root}>{blocks.map((b, i) => <BlockView key={i} b={b} />)}</div>
})

export default Markdown
