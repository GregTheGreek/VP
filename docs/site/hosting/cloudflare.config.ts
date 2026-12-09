import { bindings, defineConfig } from 'cf/config'

export default defineConfig({
  worker: {
    name: 'vp-docs',
    compatibilityDate: '2026-11-26',
    entrypoint: './worker.js',
    workersDev: false,
    previewUrls: false,
    domains: ['docs.vp.gregthegreek.com', 'vp-docs.gregthegreek.com'],
    assets: { runWorkerFirst: true },
    observability: { enabled: false },
    env: { ASSETS: bindings.assets() },
  },
})
