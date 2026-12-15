import { defineConfig } from 'vite';
import preact from '@preact/preset-vite';
import tailwindcss from '@tailwindcss/vite';

// The plausible-rs binary embeds dist/ and serves it at / with an SPA fallback.
// In dev, API calls go to a local plausible-rs (PLAUSIBLE_API, default :8000),
// or to the in-browser mock when started with `npm run dev:mock`.
export default defineConfig({
  plugins: [preact(), tailwindcss()],
  build: { outDir: 'dist', assetsDir: 'assets', target: 'es2020', sourcemap: false, cssCodeSplit: false },
  server: {
    proxy: { '/api': { target: process.env.PLAUSIBLE_API || 'http://localhost:8000', changeOrigin: true }, '/favicon': { target: process.env.PLAUSIBLE_API || 'http://localhost:8000', changeOrigin: true } },
  },
});
