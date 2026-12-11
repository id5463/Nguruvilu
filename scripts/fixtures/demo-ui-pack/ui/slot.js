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

// 顶栏插槽：这个插槽名以前只在清单里写着、没人渲染 —— 包注册进去什么都不会出现。
window.ngu.register('header.actions', (host) => {
  const chip = document.createElement('span')
  chip.textContent = 'demo-ui'
  chip.style.cssText = 'font-size:11px;padding:2px 8px;border-radius:999px;background:var(--active);color:var(--accent)'
  host.appendChild(chip)
}, 'pack:demo-ui')

// 设置页那块：包里能配的东西挂在这里，不用等壳给它开分区。
window.ngu.register('settings.extra', (host) => {
  const box = document.createElement('div')
  box.textContent = '这一段是 demo-ui 包塞进设置页的'
  box.style.cssText = 'margin-top:12px;padding:10px;border-radius:10px;font-size:12px;background:var(--panel);color:var(--muted)'
  host.appendChild(box)
}, 'pack:demo-ui')

// 包自己的一整个设置分区：壳按注册顺序给每个带 label 的注册生成导航项。
window.ngu.register('settings.section', (host) => {
  const title = document.createElement('div')
  title.textContent = 'Demo 设置'
  title.style.cssText = 'font-size:13px;font-weight:600;margin-bottom:8px'
  const note = document.createElement('div')
  note.textContent = '这一整栏由 demo-ui 包提供：壳没给它开分区，它自己注册的。'
  note.style.cssText = 'font-size:12px;color:var(--muted);line-height:1.6'
  const field = document.createElement('label')
  field.style.cssText = 'display:flex;align-items:center;gap:8px;margin-top:12px;font-size:13px'
  const box = document.createElement('input')
  box.type = 'checkbox'
  box.checked = true
  field.appendChild(box)
  field.appendChild(document.createTextNode('包自己管的开关（存在包自己那边）'))
  host.append(title, note, field)
}, 'pack:demo-ui', { label: 'Demo 设置' })
