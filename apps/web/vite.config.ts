import { defineConfig } from 'vite';

export default defineConfig({
  server: {
    proxy: {
      '/v1': { target: process.env.ROOMGUARD_DEV_API_URL || 'http://127.0.0.1:8000', ws: true },
      '/health': { target: 'http://127.0.0.1:8000' },
    },
  },
});
