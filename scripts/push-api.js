// 用 GitHub 的 Git Data API 把当前 HEAD 的整棵树推上去（HTTP 直连 + 低并发 + 续传）。
//
// # 为什么需要这条备用路
//
// `git push` 走 github.com:443，在你这网络上被稳定重置（api.github.com 却是通的）。
// 所以换一条：文件内容、目录树、提交、引用全部走 REST 接口。它产生的是**一个快照
// 提交**，完整历史留在本地 —— 网络通了 `git push -f` 就能把历史补上。
//
// # 为什么不能"一次建树带内容"
//
// 实测：`POST /git/trees` 里给条目带 `content` 时，带斜杠的路径会被当成一个名字
// （`lua/agent/loop.lua` 变成一个叫这个名字的条目），323 个文件缩成 16 个顶层条目。
// 所以老实：先建 blob → 自底向上建树 → 建提交 → 改引用。
//
// # 为什么并发只有 2、而且要续传
//
// 8 并发直接撞上二级限流（403）。而每个 blob 建好就落盘记一笔，重跑时跳过 ——
// 否则每次被限流打断都得从头再来三分钟。
//
// 用法：node push-api.js <owner/repo>

const { execFileSync } = require('node:child_process');
const fs = require('node:fs');
const path = require('node:path');

const repo = process.argv[2] || 'id5463/nguruvilu-v2';
const root = 'I:\\guruvilu-v2';
const base = `https://api.github.com/repos/${repo}`;
const cacheFile = path.join(__dirname, 'push-api-cache.json');
const CONCURRENCY = 2;

const token = execFileSync('gh', ['auth', 'token'], { encoding: 'utf8' }).trim();
if (!token) throw new Error('拿不到 gh 的 token');

function git(args) {
  return execFileSync('git', args, { cwd: root, encoding: 'utf8', maxBuffer: 64 * 1024 * 1024 });
}

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

async function call(method, url, body) {
  let last = '';
  for (let attempt = 1; attempt <= 5; attempt += 1) {
    let response;
    try {
      response = await fetch(url, {
        method,
        headers: {
          Authorization: `Bearer ${token}`,
          Accept: 'application/vnd.github+json',
          'X-GitHub-Api-Version': '2022-11-28',
          ...(body === undefined ? {} : { 'Content-Type': 'application/json' }),
        },
        body: body === undefined ? undefined : JSON.stringify(body),
      });
    } catch (error) {
      last = String(error);
      await sleep(attempt * 800);
      continue;
    }
    const text = await response.text();
    if (response.ok) return text.trim() === '' ? null : JSON.parse(text);
    last = `${response.status} ${text.slice(0, 160)}`;
    // 二级限流 / 5xx 都值得等一等；其它 4xx 是真错。
    if (![403, 429, 500, 502, 503, 504].includes(response.status)) {
      throw new Error(`${method} ${url} → ${last}`);
    }
    const pause = response.status === 403 || response.status === 429 ? 15000 * attempt : 1000 * attempt;
    console.log(`    等 ${Math.round(pause / 1000)}s（${last.slice(0, 50)}）`);
    await sleep(pause);
  }
  throw new Error(`${method} ${url} → ${last}`);
}

async function pool(items, size, worker) {
  const out = new Array(items.length);
  let next = 0;
  async function run() {
    for (;;) {
      const index = next;
      next += 1;
      if (index >= items.length) return;
      out[index] = await worker(items[index], index);
    }
  }
  await Promise.all(Array.from({ length: Math.min(size, items.length) }, run));
  return out;
}

(async () => {
  const files = git(['-c', 'core.quotepath=false', 'ls-tree', '-r', '-z', '--name-only', 'HEAD'])
    .split('\0')
    .filter((one) => one.trim() !== '');
  const head = git(['rev-parse', 'HEAD']).trim();
  const subject = git(['log', '-1', '--pretty=%s']).trim();

  console.log(`本地 HEAD ${head.slice(0, 8)}「${subject}」`);
  console.log(`文件 ${files.length} 个`);

  let cache = {};
  try { cache = JSON.parse(fs.readFileSync(cacheFile, 'utf8')); } catch (error) { cache = {}; }

  let reused = 0;
  let built = 0;
  const started = Date.now();

  const shas = await pool(files, CONCURRENCY, async (rel) => {
    if (cache[rel]) { reused += 1; return cache[rel]; }
    const raw = fs.readFileSync(path.join(root, rel));
    const made = await call('POST', `${base}/git/blobs`, {
      content: raw.toString('base64'),
      encoding: 'base64',
    });
    cache[rel] = made.sha;
    fs.writeFileSync(cacheFile, JSON.stringify(cache), 'utf8');
    built += 1;
    if (built % 25 === 0) console.log(`  blob 新建 ${built} 个（复用 ${reused}）`);
    return made.sha;
  });
  console.log(`  blob 完成：新建 ${built}，复用 ${reused}，${((Date.now() - started) / 1000).toFixed(1)}s`);

  const blobs = new Map();
  files.forEach((rel, index) => {
    const mode = (fs.statSync(path.join(root, rel)).mode & 0o111) ? '100755' : '100644';
    blobs.set(rel.replace(/\\/g, '/'), { sha: shas[index], mode });
  });

  // ---- 自底向上建树 ----
  const dirs = new Set(['']);
  for (const rel of blobs.keys()) {
    let dir = path.posix.dirname(rel);
    while (dir !== '.' && dir !== '' && !dirs.has(dir)) {
      dirs.add(dir);
      dir = path.posix.dirname(dir);
    }
  }
  const key = (dir) => (dir === '' ? '.' : dir);
  const depth = (dir) => (dir === '' ? 0 : dir.split('/').length);
  const trees = new Map();

  for (const dir of [...dirs].sort((a, b) => depth(b) - depth(a))) {
    const entries = [];
    for (const [rel, info] of blobs) {
      if (path.posix.dirname(rel) === key(dir)) {
        entries.push({ path: path.posix.basename(rel), mode: info.mode, type: 'blob', sha: info.sha });
      }
    }
    for (const sub of dirs) {
      if (sub === '' || path.posix.dirname(sub) !== key(dir)) continue;
      entries.push({ path: path.posix.basename(sub), mode: '040000', type: 'tree', sha: trees.get(sub) });
    }
    entries.sort((a, b) => a.path.localeCompare(b.path));
    const made = await call('POST', `${base}/git/trees`, { tree: entries });
    trees.set(dir, made.sha);
  }
  const rootTree = trees.get('');
  console.log(`  根树 ${rootTree.slice(0, 8)}（${dirs.size} 个目录）`);

  // ---- 提交 ----
  // 目标分支：仓库默认分支优先（这个仓库是 main，之前写死 master，结果凭空
  // 建了个孤儿分支并把内容推到那上面）。
  const branch = process.env.PUSH_BRANCH || 'main';
  let parents = [];
  try {
    const ref = await call('GET', `${base}/git/ref/heads/${branch}`);
    parents = [ref.object.sha];
    console.log(`  父提交 ${ref.object.sha.slice(0, 8)}`);
  } catch (error) {
    console.log('  ' + branch + ' 还没有，这一提交是根提交');
  }
  const commit = await call('POST', `${base}/git/commits`, {
    message: `同步自 I:\\guruvilu-v2（本地 ${head.slice(0, 8)} 的快照；完整历史在本地仓库，网络通了 git push -f 补上）\n\n${subject}`,
    tree: rootTree,
    parents,
  });
  console.log(`  提交 ${commit.sha.slice(0, 8)}`);

  try {
    await call('PATCH', `${base}/git/refs/heads/${branch}`, { sha: commit.sha, force: true });
    console.log('  ' + branch + ' 已更新');
  } catch (error) {
    await call('POST', `${base}/git/refs`, { ref: 'refs/heads/' + branch, sha: commit.sha });
    console.log('  ' + branch + ' 已创建');
  }

  const verify = await call('GET', `${base}/git/trees/${rootTree}?recursive=1`);
  const count = verify.tree.filter((one) => one.type === 'blob').length;
  console.log(`校验：远端这棵树里有 ${count} 个文件（本地 ${files.length} 个）`);
  console.log(`完成：https://github.com/${repo}`);
})().catch((error) => {
  console.error('失败：' + (error && error.message ? error.message : error));
  process.exit(1);
});
