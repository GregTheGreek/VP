import { defineConfig } from 'vocs/config'
import manifest from './publication.json' with { type: 'json' }

const version = process.env.DOCS_VERSION
const versions = JSON.parse(process.env.DOCS_VERSIONS ?? '[]')
const banner = process.env.DOCS_BANNER
const switchVersionsInPlace = `document.addEventListener('click', event => {
  const skip = event.target.closest?.('a[href$="#vocs-content"]')
  if (skip) {
    event.preventDefault()
    location.hash = 'vocs-content'
    return
  }
  const link = event.target.closest?.('a[target="_blank"]')
  if (!link || link.origin !== location.origin || event.metaKey || event.ctrlKey || event.shiftKey) return
  event.preventDefault()
  location.assign(link.href)
}, true)`

export default defineConfig({
  title: 'VP',
  description: 'A credential broker for your agents, scripts and CI.',
  srcDir: '.published',
  basePath: process.env.DOCS_BASE || '/',
  renderStrategy: 'full-static',
  checkDeadlinks: true,
  colorScheme: 'light dark',
  sidebar: manifest.pages.map(({ title, route }) => ({ text: title, link: route })),
  topNav: version ? [{ text: version, items: versions }] : undefined,
  banner: banner ? { content: banner, dismissable: false } : undefined,
  head: version ? { script: [{ innerHTML: switchVersionsInPlace }] } : undefined,
  llms: { generateMarkdown: true },
  accentColor: 'light-dark(oklch(0.68 0.19 48), oklch(0.76 0.17 55))',
})
