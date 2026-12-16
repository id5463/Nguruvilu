import { defineConfig } from 'vite';
import react from '@vitejs/plugin-react';

// `/api` is proxied rather than served from a separate origin: the kernel's HTTP
// server owns the SSE stream, and an EventSource on another origin would need
// CORS for a connection that is never going to leave this machine.
export default defineConfig({
  // 相对路径：这个页面可能挂在 /c/<会话>/ 下（壳里每个对话一个 iframe）。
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
  },
});
