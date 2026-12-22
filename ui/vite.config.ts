import { defineConfig } from 'vite';
import react from '@vitejs/plugin-react';

// `/api` is proxied rather than served from a separate origin: the kernel's HTTP
// server owns the SSE stream, and an EventSource on another origin would need
// CORS for a connection that is never going to leave this machine.
export default defineConfig({
  // 相对路径：这个页面可能挂在 /c/<会话>/ 下（壳里每个对话一个 iframe）。
  //
  // 必须相对（`./`），不能是 `/assets/...`：壳给的地址是 `/c/<id>/`，而 `/c/<id>`
  // 那一层只把前缀摘掉再交给静态文件（host/http.rs 的 `/c/` 分支）—— 绝对路径
  // 会让 iframe 里的 js/css 打到根上，拿回 404 或别人的页面，界面就是白屏。
  // 实测产物是 `./assets/index-<hash>.js`；build.rs 收进 exe 的也是这批相对引用。
  base: './',
  plugins: [react()],
  server: {
    port: 5173,
    proxy: {
      '/api': {
        target: 'http://127.0.0.1:8765',
        changeOrigin: true,
      },
    },
  },
  build: {
    outDir: 'dist',
    emptyOutDir: true,
    // KaTeX 的字体（woff2/woff/ttf，59 个文件、约 1MB）必须留在 assets/ 里当独立文件：
    // build.rs 的扩展名白名单专门收了这几种，单个 exe 才能把公式字体一起带走；
    // 而把字体 base64 内联进 CSS 会让那份 29KB 的样式表涨到一兆多，首屏就得全下载。
    // 所以这里把阈值压得很低（默认 4096 也可能吃掉最小的那几个字体），只让小图标内联。
    assetsInlineLimit: 1024,
    // 不开 sourcemap：ui/dist 是入库的（.gitignore 的 `!ui/dist/**`），而 build.rs 的
    // 白名单不收 .map —— 于是 .map 会进版本库却永远不会进 exe，只是一堆死重量。
    sourcemap: false,
    rollupOptions: {
      output: {
        // 按体积把"几乎不变"的第三方库切出来：主 chunk 从 511KB 降到 ~180KB，
        // 首屏就能先解析应用代码。katex 只在渲染公式时用到，单独一块也便于缓存
        // （它一改就要整块重下，而它其实几个月不动一次）。
        manualChunks: (id: string) => {
          if (id.includes('node_modules/katex')) return 'vendor-katex';
          if (id.includes('node_modules/react') || id.includes('node_modules/scheduler')) {
            return 'vendor-react';
          }
          return undefined;
        },
      },
    },
  },
});
