// 手机视口（390x844）验证：壳页抽屉、对话页布局。多步截图 + 指标。
const fs = require('fs');
const BASE = process.argv[2] || 'http://111.229.224.168:8088';
const OUT = process.argv[3] || 'I:\\guruvilu-v2\\tmp';
const CONV = process.argv[4] || '';

async function main() {
  const list = await (await fetch('http://127.0.0.1:9333/json/list')).json();
  const page = list.find((t) => t.type === 'page');
  const ws = new WebSocket(page.webSocketDebuggerUrl);
  let id = 0;
  const pending = new Map();
  ws.onmessage = (ev) => { const m = JSON.parse(ev.data); if (m.id && pending.has(m.id)) { pending.get(m.id)(m); pending.delete(m.id); } };
  await new Promise((res, rej) => { ws.onopen = res; ws.onerror = rej; });
  const call = (method, params) => new Promise((res) => { id += 1; pending.set(id, res); ws.send(JSON.stringify({ id, method, params: params || {} })); });
  const wait = (ms) => new Promise((r) => setTimeout(r, ms));
  const shot = async (name) => {
    const r = await call('Page.captureScreenshot', { format: 'png' });
    fs.writeFileSync(OUT + '\\' + name, Buffer.from(r.result.data, 'base64'));
  };
  const evaluate = async (expr) => {
    const r = await call('Runtime.evaluate', { expression: expr, awaitPromise: true, returnByValue: true });
    return r.result && r.result.result ? r.result.result.value : JSON.stringify(r).slice(0, 200);
  };
  await call('Emulation.setDeviceMetricsOverride', { width: 390, height: 844, deviceScaleFactor: 2, mobile: true });
  await call('Page.enable');
  await call('Page.navigate', { url: BASE + '/' });
  await wait(4800);
  await shot('mob-shell3.png');
  console.log('shell:', await evaluate(`JSON.stringify({ w: innerWidth, mobbar: getComputedStyle(document.getElementById('mobbar')).display, asideX: getComputedStyle(document.querySelector('aside')).transform, scrim: getComputedStyle(document.getElementById('scrim')).display, iframeW: Math.round((document.querySelector('iframe.frame.on')||{getBoundingClientRect(){return {width:0}}}).getBoundingClientRect().width), mobtitle: document.getElementById('mobtitle').textContent })`));
  await evaluate(`document.getElementById('menu').click()`);
  await wait(500);
  await shot('mob-drawer.png');
  console.log('drawer:', await evaluate(`JSON.stringify({ menu: document.body.classList.contains('menu'), asideX: getComputedStyle(document.querySelector('aside')).transform, scrim: getComputedStyle(document.getElementById('scrim')).display, asideW: Math.round(document.querySelector('aside').getBoundingClientRect().width) })`));
  await evaluate(`document.getElementById('scrim').click()`);
  await wait(400);
  console.log('after scrim:', await evaluate(`JSON.stringify({ menu: document.body.classList.contains('menu'), asideX: getComputedStyle(document.querySelector('aside')).transform })`));
  if (CONV) {
    await call('Page.navigate', { url: BASE + '/c/' + CONV + '/' });
    await wait(4000);
    await shot('mob-conv3.png');
    console.log('conv:', await evaluate(`JSON.stringify({ w: innerWidth, embedded: document.documentElement.dataset.embedded, panels: [...document.querySelectorAll('.nv-panel')].map(a => getComputedStyle(a).display), mainPad: getComputedStyle(document.querySelector('.nv-main')).paddingLeft, streamW: Math.round(document.querySelector('.ngu-stream').getBoundingClientRect().width), composerW: Math.round((document.querySelector('textarea')||{getBoundingClientRect(){return {width:0}}}).getBoundingClientRect().width) })`));
  }
  ws.close();
}
main().catch((e) => { console.error('ERR', e.message); process.exit(1); });
