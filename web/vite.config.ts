import { defineConfig } from 'vite';

// 開發：cargo run（後端，debug 預設 port 8089）+ npm run dev（Vite HMR），/api 代理到後端。
// 後端換了 port 時：DEV_API=http://127.0.0.1:xxxx npm run dev
const api = process.env.DEV_API ?? 'http://127.0.0.1:8089';

export default defineConfig({
  server: {
    proxy: { '/api': api },
  },
  build: {
    outDir: 'dist',
    emptyOutDir: true,
  },
});
