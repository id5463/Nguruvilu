import { base } from '../services/api'
// 把包带的界面装进壳里。
//
// # 约定（包这边不需要清单字段，也不需要构建工具）
//
// 一个包的 `ui/` 目录里最多三种东西，名字固定：
//
//   theme.css   —— 样式/外观。加载即生效，能整块换掉配色、间距、字体
//   slot.js     —— 普通 ES 模块。拿 `window.ngu.register(插槽名, 挂载函数)` 往里放东西
//   panel.html  —— 右栏面板。跑在 iframe 里，和壳互不污染
//
// 用目录约定而不是清单字段：清单多一个字段，作者就多一处会写错的地方，而"目录里
// 有没有这个文件"是零成本的真相。内核那边（`cli.main.publish_packs`）做的就是
// 看这三个文件在不在，然后把清单推给 `/api/packs`。
//
// # 为什么面板是 iframe
//
// 一个包的 CSS 会整块盖掉另一个包的（旧版就是这样：`<style id="pack-css">` 每次
// 整块重写），一个包的 JS 抛错会把整个界面拖下水。iframe 把这两件事都关在门外，
// 代价只是跨窗口要 `postMessage`。

import { register, unregister } from './slots';

interface PackUi {
  id: string;
  version?: string;
  /** 包目录名（`<名字>-<版本>`）。界面文件按目录取，所以这个才是 URL 那一段。 */
  dir?: string;
  css?: boolean;
  js?: boolean;
  panel?: boolean;
}

const loaded = new Set<string>();

/** 包界面文件的根。用 `dir`（目录名）而不是 `id`（包名）—— 两者不一样。 */
const baseOf = (pack: PackUi): string =>
  `/packs/${encodeURIComponent(pack.dir ?? pack.id)}/ui`;

/** 加一张样式表。同一个包重复加载会被记住，不会叠两份。 */
function addStylesheet(pack: PackUi): void {
  if (stylesheets().some((link) => link.dataset.nguPack === pack.id)) return;
  const href = `${baseOf(pack)}/theme.css`;
  const link = document.createElement('link');
  link.rel = 'stylesheet';
  link.href = href;
  link.dataset.nguPack = pack.id;
  link.onerror = () => console.warn(`[ngu] 包的样式加载失败：${href}`);
  document.head.appendChild(link);
}

/**
 * 已经加进 <head> 的包样式表。
 *
 * 不写 `querySelector('link[data-ngu-pack="…"]')`：包名是磁盘上来的字符串，
 * 里面有引号或括号就会把选择器拼坏（要么匹配不到，要么匹配到别人的）。逐个比
 * `dataset` 就没有这一层，而且"是谁的"这个判据和写进去时是同一个字段。
 */
function stylesheets(): HTMLLinkElement[] {
  return Array.from(document.head.querySelectorAll<HTMLLinkElement>('link[data-ngu-pack]'));
}

/** 右栏面板：一个 iframe，隔离样式和脚本。 */
function addPanel(pack: PackUi): void {
  const src = `${baseOf(pack)}/panel.html`;
  register('panel', (host) => {
    const frame = document.createElement('iframe');
    frame.src = src;
    frame.title = `包面板：${pack.id}`;
    // 面板和页面的唯一约定：它可以用 postMessage 说话，壳不主动喂它状态 ——
    // 那会让"面板"变成"第二个必须跟着内核改的前端"。
    frame.setAttribute('sandbox', 'allow-scripts allow-forms allow-same-origin');
    frame.style.cssText = 'width:100%;height:100%;border:0;background:transparent;display:block';
    host.appendChild(frame);
    return () => frame.remove();
  // owner 用**包名**（不是目录名）：目录带版本号，而"会话点名了哪些包"用的是包名。
  }, `pack:${pack.id}`);
}

/**
 * 撤掉已经不在清单里的包。
 *
 * 停用一个包（设置页的启停 / 磁盘上删了）之后，它的样式表、插槽贡献、右栏面板
 * 都还留在页面上 —— 因为 `loaded` 只记"装过"，没有任何地方做过"卸下"。结果是
 * 用户点了"停用"、界面一个像素都没变，刷新才生效。
 *
 * 判据是清单本身：清单是磁盘的真相（`cli.main.publish_packs` 在那儿看三件文件），
 * 不在清单里就是不该在页面上。只在清单读成功时才做这件事 —— 读不到时保持现状，
 * 那才是"后端一时答不上来"而不是"包全没了"。
 */
function reconcile(present: Set<string>): number {
  let dropped = 0;
  for (const id of Array.from(loaded)) {
    if (present.has(id)) continue;
    loaded.delete(id);
    unregister(`pack:${id}`);
    for (const link of stylesheets()) {
      // 只拿掉这个包自己那张：别的包的样式不该跟着掉，所以按 dataset 精确比。
      if (link.dataset.nguPack === id) link.remove();
    }
    dropped += 1;
  }
  return dropped;
}

/**
 * 读一次包清单并把它们装上。返回装上去了几个包。
 *
 * 失败一律吞掉并打日志：包带坏了界面不该让整个页面打不开 —— 但也不能静默，
 * 所以每一条失败都有一条 console 线索。
 */
export async function loadPackUi(): Promise<number> {
  let packs: PackUi[] = [];
  try {
    const response = await fetch(base() + '/api/packs', { cache: 'no-store' });
    if (!response.ok) throw new Error(`HTTP ${response.status}`);
    const body: unknown = await response.json();
    packs = Array.isArray(body) ? (body as PackUi[]) : [];
  } catch (e) {
    console.warn('[ngu] 读不到包清单，界面按原生样式跑', e);
    return 0;
  }

  // 清单读到了：先把已经下线的包卸掉，再装新的。顺序不能反 —— 反了的话同一个
  // 包里被"卸下又装上"会多叠一份样式/一次注册。
  reconcile(new Set(packs.map((pack) => pack?.id).filter((id): id is string => typeof id === 'string')));

  let count = 0;
  for (const pack of packs) {
    if (typeof pack?.id !== 'string' || loaded.has(pack.id)) continue;
    loaded.add(pack.id);
    count += 1;
    if (pack.css === true) addStylesheet(pack);
    if (pack.panel === true) addPanel(pack);
    if (pack.js === true) {
      const url = `${baseOf(pack)}/slot.js`;
      // @vite-ignore：这个 URL 是运行期才知道的，打包器不该试着解析它。
      await import(/* @vite-ignore */ url).then(
        () => console.info(`[ngu] 包 ${pack.id} 的界面脚本已加载`),
        (e: unknown) => console.warn(`[ngu] 包 ${pack.id} 的界面脚本加载失败：${url}`, e),
      );
    }
  }
  return count;
}

/** 已经装过哪些包。给设置面板用。 */
export function loadedPacks(): string[] {
  return [...loaded].sort();
}
