import { bindings, defineConfig } from 'cf/config'

export default defineConfig({
  worker: {
    name: 'vp-landing',
    compatibilityDate: '2026-11-26',
    entrypoint: './worker.js',
    workersDev: false,
    previewUrls: false,
    domains: ['vp.gregthegreek.com'],
    assets: { runWorkerFirst: true },
    observability: { enabled: false },
    env: { ASSETS: bindings.assets() },
  },
})
