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
