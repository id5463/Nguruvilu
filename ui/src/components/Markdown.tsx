import { memo, useCallback, useEffect, useMemo, useRef, useState, type CSSProperties, type ReactNode } from 'react'
import katex from 'katex'
import { copyText } from '../services/clipboard'
import {
  ESCAPABLE, LINK, cleanHref, codeClass, hrefOk, matchCodeSpan, matchInlineMath, parseIncremental,
  type Block, type Group, type Item, type ParseState,
} from './markdown-core'

// 代码块右上角的「复制」：内联样式的点按区只有 1px 上下内边距（真机 390 上实测 26×46，触控建议值 44），
// 触控时容易点空 —— 点空之后 1.5 秒内没有任何反馈，看起来像「按钮坏了」。
// `:hover` / `@media (pointer:coarse)` 写不进行内样式，所以配一张样式表：
// 桌面给一个够宽的悬停底，触屏把点按区抬到 44px 的建议值。类名挂在按钮上。
const MD_CSS = `
.ngu-copy{border:1px solid var(--border,#e3e6ea);border-radius:6px;background:transparent;
  color:var(--muted,#5f6672);font:inherit;font-size:12px;line-height:1.3;cursor:pointer;
  min-height:26px;padding:3px 10px;transition:background-color .12s ease,color .12s ease}
.ngu-copy:hover{background:var(--hover,rgba(0,0,0,.045));color:var(--fg,#1a1c1f)}
.ngu-copy:focus-visible{outline:2px solid var(--accent,#2f6feb);outline-offset:2px}
/* 字号也写在表里：写进行内样式的话它会盖住下面这条媒体查询（行内优先级更高）。 */
@media (pointer:coarse){.ngu-copy{min-height:44px;padding:10px 16px;font-size:13px}}
@media (prefers-reduced-motion:reduce){.ngu-copy{transition:none}}

/* 横滚的"边缘阴影"（只给代码块）：真机 390 上代码块会横向溢出（实测 pre scrollW=683 /
   clientW=276），但手机上（无 hover、看不到滚动条）看起来像"内容就到此为止"，被切掉的半截
   没有任何提示。background-attachment: local 是个经典技巧：local 那两层跟着内容一起滚
   （用自己的底色把阴影盖住），scroll 那两层钉在容器上（就是那两片阴影）。不溢出时
   local 层正好盖满，阴影自动消失 —— "有没有溢出"仍然是浏览器量出来的，不是猜的。

   为什么只给代码块、不给表格：这个技巧要求"盖住阴影的底色 == 容器真实底色"。
   pre 自己就铺着 --code-bg，自洽；表格外层是透明的，可能在用户气泡里（气泡底是
   --active 而不是 --bg），照抄 --bg 会在气泡边上画出一道白条。宁可少一个提示，不要错色。
   （这段注释里不能出现反引号：它在模板字符串里，会把字符串截断。） */
.ngu-code-scroll{
  background-repeat:no-repeat;
  background-size:26px 100%,26px 100%,12px 100%,12px 100%;
  background-position:left center,right center,left center,right center;
  background-attachment:local,local,scroll,scroll;
  background-image:
    linear-gradient(to right,var(--code-bg,#f4f4f5) 30%,rgba(0,0,0,0)),
    linear-gradient(to left,var(--code-bg,#f4f4f5) 30%,rgba(0,0,0,0)),
    linear-gradient(to right,rgba(0,0,0,.20),rgba(0,0,0,0)),
    linear-gradient(to left,rgba(0,0,0,.20),rgba(0,0,0,0));
}
`;

if (typeof document !== 'undefined' && !document.getElementById('ngu-md-css')) {
  const sheet = document.createElement('style');
  sheet.id = 'ngu-md-css';
  sheet.textContent = MD_CSS;
  document.head.appendChild(sheet);
}

// 内联样式只管位置/尺寸，颜色、悬停、触控点按区、横滚阴影交给上面那张表（同一份色板变量，兜底值一致）。
const S: Record<string, CSSProperties> = {
  root: { lineHeight: 1.65, wordBreak: 'break-word' },
  p: { margin: '0.5em 0' }, h: { margin: '0.9em 0 0.4em', lineHeight: 1.3, fontWeight: 600 },
  hr: { border: 0, borderTop: '1px solid var(--border, #e4e4e7)', margin: '1em 0' },
  a: { color: 'var(--accent, #2563eb)', textDecoration: 'underline', textUnderlineOffset: 2 },
  code: { background: 'var(--code-bg, #f4f4f5)', border: '1px solid var(--border, #e4e4e7)', borderRadius: 4, padding: '0.1em 0.35em', fontFamily: 'ui-monospace, SFMono-Regular, Menlo, Consolas, monospace', fontSize: '0.9em' },
  pre: { margin: '0.6em 0', background: 'var(--code-bg, #f4f4f5)', border: '1px solid var(--border, #e4e4e7)', borderRadius: 8, overflow: 'hidden', maxWidth: '100%' },
  head: { display: 'flex', alignItems: 'center', justifyContent: 'space-between', gap: 8, padding: '4px 8px', borderBottom: '1px solid var(--border, #e4e4e7)', color: 'var(--muted, #71717a)', fontSize: 12, minHeight: 26 },
  body: { margin: 0, padding: '10px 12px', overflowX: 'auto', maxWidth: '100%', overscrollBehaviorX: 'contain', WebkitOverflowScrolling: 'touch', fontFamily: 'ui-monospace, SFMono-Regular, Menlo, Consolas, monospace', fontSize: '0.85em', lineHeight: 1.55, tabSize: 4 },
  list: { margin: '0.4em 0', paddingLeft: '1.5em' },
  // 窄屏（390px）上表格没有最小宽度就会被压成"一个字一行"的竖排中文：浏览器宁可挤字也不触发横滚。
  // 两道下限叠加（见 BlockView）：每列表头至少 6rem（约四个中文字 + 内边距），整表至少
  // 列数 × 6rem —— 表头那一条保证"没有任何一列被压到比 6rem 还窄"，整表那一条保证外层一定
  // 横滚而不是继续挤。宽屏上这两个下限都小于自然宽度，无感。
  tableWrap: { overflowX: 'auto', maxWidth: '100%', margin: '0.6em 0', overscrollBehaviorX: 'contain', WebkitOverflowScrolling: 'touch' },
  table: { borderCollapse: 'collapse', fontSize: '0.95em', margin: 0 },
  cell: { border: '1px solid var(--border, #e4e4e7)', padding: '4px 10px' },
  headCell: { minWidth: '6rem' },
  // 引用块：左边一条竖线 + 弱色文字，够区分层级，又不引入新色板。
  quote: { margin: '0.5em 0', padding: '0.1em 0 0.1em 0.8em', borderLeft: '3px solid var(--border, #e4e4e7)', color: 'var(--muted, #71717a)' },
  // KaTeX 的行内公式自带 display:inline-block，不需要额外外边距；块级公式横向可滚（宽矩阵/长推导）。
  mathInline: { display: 'inline', padding: '0 0.05em' },
  mathBlock: { display: 'block', margin: '0.7em 0', overflowX: 'auto', overflowY: 'hidden', maxWidth: '100%' },
}

const H_SIZE = ['', '1.5em', '1.3em', '1.15em', '1.05em', '1em', '0.95em']

// KaTeX 渲染是纯函数（同样 tex 永远同样 HTML），但每条公式在消息里可能重复出现
// （系统提示常把同一条公式抄好几遍）。留一个**有上限**的缓存：超了直接清空重来，
// 不按 LRU 记账 —— 公式串本身很小，条目数上限就足以封住内存。
const MATH_CACHE_MAX = 256
const mathCache = new Map<string, string>()

function renderMath(tex: string, display: boolean): string {
  const key = (display ? 'D' : 'I') + tex
  const hit = mathCache.get(key)
  if (hit !== undefined) return hit
  let html = ''
  try {
    // trust 保持默认 false：\href / \htmlClass 这类会生成可点链接或任意属性的命令一律不执行；
    // throwOnError:false 让 KaTeX 把原始 TeX 标红显示，不会整条消息崩掉。
    html = katex.renderToString(tex, { displayMode: display, throwOnError: false, strict: 'ignore', trust: false })
  } catch {
    html = ''
  }
  if (mathCache.size >= MATH_CACHE_MAX) mathCache.clear()
  mathCache.set(key, html)
  return html
}

// KaTeX 输出的是 HTML 字符串（自带 MathML 供读屏/复制用）。memo：流式输出时只换最后一个块，
// 前面已经算好的公式不该因为父组件重渲染而再跑一遍 KaTeX。
const MathTex = memo(function MathTex({ tex, display }: { tex: string; display: boolean }) {
  const html = useMemo(() => renderMath(tex, display), [tex, display])
  // KaTeX 解析失败（或输出为空）时退回原样 TeX 文本：宁可让人看到源码，也不要凭空消失。
  if (html === '') return <span>{display ? `$$${tex}$$` : `$${tex}$`}</span>
  return (
    <span
      className={display ? 'ngu-math ngu-math-block' : 'ngu-math'}
      style={display ? S.mathBlock : S.mathInline}
      // eslint-disable-next-line react/no-danger -- 来源是 KaTeX 的输出，trust:false 下不允许任意属性/链接
      dangerouslySetInnerHTML={{ __html: html }}
    />
  )
})

function inline(text: string, kp: string, depth = 0): ReactNode[] {
  const out: ReactNode[] = []
  let buf = '', i = 0, n = 0
  const key = () => kp + n++   // key 只用于消 React 的数组警告，编号本身没有语义
  const put = (node: ReactNode) => { if (buf) out.push(buf); buf = ''; out.push(node) }
  while (i < text.length) {
    const c = text[i]
    // LaTeX 公式（$…$、$$…$$、\(…\)、\[…\]）必须先于 `\` 转义与 `*`/`_` 强调认出来，
    // 否则 x_1、\frac 里的符号先被 markdown 吃掉。判定在 markdown-core 里（可单测）。
    if (c === '$' || c === '\\') {
      const m = matchInlineMath(text, i)
      if (m) {
        put(<MathTex key={key()} tex={m.tex} display={m.display} />)
        i = m.next
        continue
      }
    }
    if (c === '\\' && ESCAPABLE.test(text[i + 1] ?? '')) { buf += text[i + 1]; i += 2; continue }
    if (c === '\n') { put(<br key={key()} />); i++; continue }
    if (c === '`') {
      const m = matchCodeSpan(text, i)
      // 没闭合就原样当文字（把开头的反引号留在正文里），不能吞掉后面的内容。
      if (!m) {
        let k = 0
        while (text[i + k] === '`') k++
        buf += text.slice(i, i + k)
        i += k
        continue
      }
      put(<code key={key()} style={S.code}>{m.raw}</code>)
      i = m.next
      continue
    }
    if (c === '[') {
      const m = LINK.exec(text.slice(i))
      if (m) {
        const label = inline(m[1], key() + 't', depth + 1)
        // 协议白名单在 markdown-core.hrefOk：javascript:/data:/vbscript: 不进 href。
        put(hrefOk(m[2])
          ? <a key={key()} href={cleanHref(m[2])} target="_blank" rel="noopener noreferrer nofollow" style={S.a}>{label}</a>
          : <span key={key()}>{label}</span>)
        i += m[0].length
        continue
      }
    }
    if (c === '*' || c === '_') {
      const d = text[i + 1] === c ? c + c : c
      const end = text.indexOf(d, i + d.length)
      // 必须有**真的**闭合定界符：以前用 indexOf(...) >>> 0 把 -1 变成天文数字再 slice，
      // "2*3" 这种没有闭合的行内乘法会被当成斜体并吞掉 `*`。
      const body = end < 0 ? '' : text.slice(i + d.length, end)
      // body 两头带空白时不认作强调（"2 * 3 * 4" 不该变斜体）；`_` 还要求左侧是词边界，
      // 否则 snake_case 会被吃掉半截。
      const ok = body !== '' && !/^\s/.test(body) && !/\s$/.test(body) && depth < 8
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

// memo：流式输出时前面代码块内容没变，复用块对象（reuseBlocks）+ 这里直接跳过整棵子树。
const CodeBlock = memo(function CodeBlock({ lang, code }: { lang: string; code: string }) {
  const [state, setState] = useState('')
  const timer = useRef<number | undefined>(undefined)
  // 卸载时清掉计时器：消息被删/被切走以后回调还跑，会去 setState 已卸载的组件。
  useEffect(() => () => { if (timer.current !== undefined) window.clearTimeout(timer.current) }, [])
  // 失败要明说：静默成功会让人以为粘贴板里是代码，实际是上一次的内容。
  const copy = useCallback(() => {
    const done = (ok: boolean) => {
      setState(ok ? '已复制' : '复制失败：请手动选中复制')
      if (timer.current !== undefined) window.clearTimeout(timer.current)
      timer.current = window.setTimeout(() => setState(''), 1500)
    }
    // 走 copyText：http 访问时 navigator.clipboard 不可用，那里有 execCommand 兜底；
    // 它自己不会 reject，这里仍挂一个失败分支，免得将来改实现后出现 unhandled rejection。
    void copyText(code).then(done, () => done(false))
  }, [code])
  const cls = codeClass(lang)
  return (
    <div style={S.pre}>
      <div style={S.head}>
        {/* 语言标签原样显示（`py`/`lua` 是有用信息），class 里只放净化后的字符 */}
        <span>{lang || 'text'}</span>
        {/* ngu-copy：把颜色/悬停/触控点按区交给样式表（点按区是按 pointer:coarse 分的，
            行内样式写不出媒体查询）。aria-live 让「已复制」被读屏念出来。 */}
        <button type="button" onClick={copy} className="ngu-copy" aria-label="复制代码" aria-live="polite" title="复制代码">{state || '复制'}</button>
      </div>
      {/* class="language-x" 让富文本/复制/高亮器都能认出语言；没有内置高亮器，所以只带标签不假装高亮。
          ngu-code-scroll：横向溢出时给左右两片"还有内容"的阴影（见样式表那段注释）。 */}
      <pre className="ngu-code-scroll" style={S.body}><code className={cls}>{code}</code></pre>
    </div>
  )
})

const BlockView = memo(function BlockView({ b }: { b: Block }) {
  if (b.t === 'math') return <MathTex tex={b.tex} display={b.display} />
  if (b.t === 'code') return <CodeBlock lang={b.lang} code={b.code} />
  if (b.t === 'h') {
    const Tag = ('h' + b.level) as 'h1'
    return <Tag style={{ ...S.h, fontSize: H_SIZE[b.level] }}>{inline(b.text, 'h')}</Tag>
  }
  if (b.t === 'hr' || b.t === 'p') return b.t === 'hr' ? <hr style={S.hr} /> : <p style={S.p}>{inline(b.text, 'p')}</p>
  if (b.t === 'quote') return <blockquote style={S.quote}>{b.blocks.map((c, i) => <BlockView key={i} b={c} />)}</blockquote>
  if (b.t === 'table') {
    const row = (cs: string[], r: string, T: 'th' | 'td') => cs.map((c, k) =>
      <T key={k} style={{ ...S.cell, ...(T === 'th' ? S.headCell : null), textAlign: b.align[k] }}>{inline(c, r + k)}</T>)
    // 390px 上 4 列被压到一个字一行：给每列留一个最小宽度（6rem ≈ 三四个中文字加内边距），
    // 整表最小宽度 = 列数 × 6rem；屏幕窄于它就由外层容器横滚，宽屏上这个下限小于自然宽度、无感。
    // 两道下限都要：只有整表 min-width 时，浏览器仍然能把某一列单独压窄去满足它（列宽是
    // 按"内容 max-content 除以可用宽度"再分配的），表头那一条才是"没有哪列比 6rem 窄"的保证。
    const minWidth = b.head.length * 6 + 'rem'
    return (
      <div style={S.tableWrap}>
        <table style={{ ...S.table, minWidth }}>
          <thead><tr>{row(b.head, 'th', 'th')}</tr></thead>
          <tbody>{b.rows.map((cs, r) => <tr key={r}>{row(cs, 'td' + r + '.', 'td')}</tr>)}</tbody>
        </table>
      </div>
    )
  }
  // 不建列表树：连续同层项切成一组，depth 只换成缩进量。视觉与嵌套一致，代码少一半。
  const gs = b.items.reduce<Group[]>((acc, it: Item) => {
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
})

export const Markdown = memo(function Markdown({ text }: { text: string }) {
  // 流式输出时每个 delta 只解析"还在变的那一块"（parseIncremental：尾段重解析 + 前块沿用对象
  // 引用），内容没变的块沿用同一引用，于是 memo 掉的 BlockView 直接跳过 —— 解析和渲染都不
  // 再随消息长度线性重复。文本变短/前缀被改时它自己退回整篇重解析，结果与 parseBlocks 等价。
  // 在 render 里写 ref 通常要小心，但这里只当"上一次的解析状态"用，且复用判据是**内容相等**：
  // 就算并发渲染被丢弃、或 StrictMode 下重复调用，最坏也只是多解析一次，不会画错东西。
  const prev = useRef<ParseState | null>(null)
  const blocks = useMemo(() => {
    const next = parseIncremental(prev.current, text ?? '')
    prev.current = next
    return next.blocks
  }, [text])
  return <div style={S.root}>{blocks.map((b, i) => <BlockView key={i} b={b} />)}</div>
})

export default Markdown
