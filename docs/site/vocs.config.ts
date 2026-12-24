import { execFileSync } from 'node:child_process'
import { defineConfig } from 'vocs/config'
import manifest from './publication.json' with { type: 'json' }

const version = process.env.DOCS_VERSION
const versions = JSON.parse(process.env.DOCS_VERSIONS ?? '[]')
const banner = process.env.DOCS_BANNER
const released = Boolean(process.env.DOCS_BASE)
const sources = new Map(manifest.pages.map(({ route, source }) => [route, source]))
const lastCommitted = (source: string) => execFileSync('git', ['log', '-1', '--format=%cI', '--', source], { cwd: import.meta.dirname, encoding: 'utf8' }).trim() || false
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
  title: 'VP (vault proxy)',
  description: 'VP (vault proxy) is a self-hosted, open-source credential broker for AI coding agents, scripts and CI.',
  baseUrl: 'https://docs.vp.gregthegreek.com',
  ogImageUrl: 'https://vp.gregthegreek.com/og.png',
  sitemap: released ? false : {
    include: path => sources.has(path),
    lastmod: path => lastCommitted(sources.get(path)),
  },
  srcDir: '.published',
  basePath: process.env.DOCS_BASE || '/',
  renderStrategy: 'full-static',
  checkDeadlinks: true,
  colorScheme: 'light dark',
  sidebar: manifest.pages.map(({ title, route }) => ({ text: title, link: route })),
  topNav: version ? [{ text: version, items: versions }] : undefined,
  banner: banner ? { content: banner, dismissable: false } : undefined,
  head: { base: false, script: version ? [{ innerHTML: switchVersionsInPlace }] : undefined },
  llms: { generateMarkdown: true },
  accentColor: 'light-dark(oklch(0.68 0.19 48), oklch(0.76 0.17 55))',
})
