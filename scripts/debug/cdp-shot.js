// 用 CDP 抓手机视口截图（Node 24 自带 WebSocket）。
// 用法：node cdp-shot.js <url> <out.png> [width] [height] [waitMs]
const url = process.argv[2];
const out = process.argv[3];
const width = Number(process.argv[4] || 390);
const height = Number(process.argv[5] || 844);
const waitMs = Number(process.argv[6] || 3500);
const fs = require('fs');

async function main() {
  const list = await (await fetch('http://127.0.0.1:9333/json/list')).json();
  const page = list.find((t) => t.type === 'page');
  if (!page) throw new Error('no page target');
  const ws = new WebSocket(page.webSocketDebuggerUrl);
  let id = 0;
  const pending = new Map();
  ws.onmessage = (ev) => {
    const msg = JSON.parse(ev.data);
    if (msg.id && pending.has(msg.id)) { pending.get(msg.id)(msg); pending.delete(msg.id); }
  };
  await new Promise((res, rej) => { ws.onopen = res; ws.onerror = rej; });
  const call = (method, params) => new Promise((res) => { id += 1; pending.set(id, res); ws.send(JSON.stringify({ id, method, params: params || {} })); });
  await call('Emulation.setDeviceMetricsOverride', { width, height, deviceScaleFactor: 2, mobile: true });
  await call('Page.enable');
  await call('Page.navigate', { url });
  await new Promise((r) => setTimeout(r, waitMs));
  const shot = await call('Page.captureScreenshot', { format: 'png' });
  const data = shot.result && shot.result.data;
  if (!data) throw new Error('no screenshot data: ' + JSON.stringify(shot).slice(0, 200));
  fs.writeFileSync(out, Buffer.from(data, 'base64'));
  console.log('ok', out, fs.statSync(out).size, 'bytes');
  ws.close();
}
main().catch((e) => { console.error('ERR', e.message); process.exit(1); });
