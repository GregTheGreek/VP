import { cloudflare } from '@cloudflare/vite-plugin'
import { defineConfig } from 'vite'

export default defineConfig({
  publicDir: '../dist/public',
  server: { cors: false },
  preview: { cors: false },
  plugins: [cloudflare()],
})
