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
    env: {
      ASSETS: bindings.assets(),
      DB: bindings.d1({ id: 'bd618018-e158-4564-b92c-3d9703f5ddfb' }),
      SENDER_KEY: bindings.secret(),
      ACCESS_TEAM: bindings.text('https://g-01d.cloudflareaccess.com'),
      ACCESS_AUD: bindings.text('bbe2c2fefa6bcb43f1309253150da8a999fdc7a09f0222f0fe0dcf74c6e84600'),
      ADMIN_EMAIL: bindings.text('g@gregthegreek.com'),
    },
  },
})
