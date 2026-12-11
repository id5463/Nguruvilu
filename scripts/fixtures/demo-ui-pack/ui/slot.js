// 普通 ES 模块，不需要构建工具。壳只给一块 HTMLElement。
window.ngu.register('sidebar.footer', (host) => {
  const box = document.createElement('div')
  box.textContent = '这个侧栏底部是 demo-ui 包放上去的'
  box.style.cssText = 'margin:8px;padding:6px;font-size:12px;background:var(--accent-soft);color:var(--accent)'
  host.appendChild(box)
}, 'pack:demo-ui')

window.ngu.register('composer.above', (host) => {
  const el = document.createElement('div')
  el.textContent = '↑ 输入框上方这块也是包里挂的'
  el.style.cssText = 'font-size:12px;color:var(--accent);padding:4px 2px'
  host.appendChild(el)
}, 'pack:demo-ui')

// 消息级插槽：壳把这条消息本身交过来（ctx.message）。
window.ngu.register('message.actions', (host, ctx) => {
  const who = ctx && ctx.message ? ctx.message.role : '?'
  const btn = document.createElement('button')
  btn.type = 'button'
  btn.textContent = '包按钮 ' + who
  btn.style.cssText = 'margin:2px 0 6px;padding:2px 8px;font-size:11px;border-radius:6px;border:1px solid var(--border)'
  host.appendChild(btn)
}, 'pack:demo-ui')
