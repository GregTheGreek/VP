import assert from 'node:assert/strict'
import { createHash } from 'node:crypto'
import { copyFileSync, existsSync, lstatSync, mkdirSync, readFileSync, readdirSync, rmSync, writeFileSync } from 'node:fs'
import { dirname, join, relative, resolve } from 'node:path'
import { fileURLToPath } from 'node:url'
import GithubSlugger from 'github-slugger'
import { unified } from 'unified'
import remarkParse from 'remark-parse'

const root = resolve(dirname(fileURLToPath(import.meta.url)), '..')
const repo = resolve(root, '../..')
const manifest = JSON.parse(readFileSync(join(root, 'publication.json'), 'utf8'))
const parser = unified().use(remarkParse)
const requireThat = (ok, message) => assert.ok(ok, message)
const text = node => node.value ?? (node.children ?? []).map(text).join('')
const walk = (node, fn) => { fn(node); for (const child of node.children ?? []) walk(child, fn) }
const read = path => readFileSync(path, 'utf8')

function files(directory) {
  return readdirSync(directory).flatMap(name => {
    const path = join(directory, name)
    requireThat(!lstatSync(path).isSymbolicLink(), `Symlink forbidden: ${path}`)
    return lstatSync(path).isDirectory() ? files(path) : [path]
  })
}

function scan(value, path) {
  const forbidden = [
    /-----BEGIN (?:RSA |EC |OPENSSH )?PRIVATE KEY-----/,
    /\b(?:vpt|vpe|vpm|vpk)_[A-Za-z0-9_-]{8,}/,
    /\b(?:gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|AKIA[A-Z0-9]{16})/,
    /\bsk-(?:ant-|proj-)?[A-Za-z0-9_-]{20,}/,
    /\b[A-Za-z0-9_.-]+\.ts\.net\b/i,
    /\b(?:boxd|VP_RELEASE_SIGNING_KEY_B64|CLOUDFLARE_API_TOKEN)\b/,
  ]
  for (const pattern of forbidden) requireThat(!pattern.test(value), `Publication scan rejected ${path}: ${pattern}`)
  const fixture = manifest.frameworkFixtures.find(entry => new RegExp(entry.bundle).test(path))
  if (fixture) {
    const upstream = read(join(root, 'node_modules', fixture.origin))
    requireThat(createHash('sha256').update(upstream).digest('hex') === fixture.sha256, `Framework fixture changed: ${path}`)
    for (const address of fixture.addresses) value = value.replaceAll(`\`${address}\``, '')
  }
  const octet = '(?:25[0-5]|2[0-4]\\d|1\\d\\d|[1-9]?\\d)'
  const privateIp = new RegExp(`\\b(?:100\\.(?:6[4-9]|[7-9]\\d|1[01]\\d|12[0-7])|10\\.${octet}|192\\.168|172\\.(?:1[6-9]|2\\d|3[01]))\\.${octet}\\.${octet}\\b`)
  requireThat(!privateIp.test(value), `Private address rejected: ${path}`)
}

function source() {
  requireThat(manifest.assets.length === 0, 'Assets require a separate review before publication')
  const routes = new Map()
  const selected = new Set()
  for (const page of manifest.pages) {
    requireThat(/^content\/[a-z-]+\.md$/.test(page.source), `Unapproved source path: ${page.source}`)
    requireThat(/^\/(?:[a-z-]+)?$/.test(page.route), `Invalid route: ${page.route}`)
    requireThat(typeof page.description === 'string' && page.description.length >= 50 && page.description.length <= 160, `Description of 50 to 160 characters required: ${page.source}`)
    requireThat(!routes.has(page.route) && !selected.has(page.source), 'Duplicate page')
    const path = join(root, page.source)
    requireThat(!lstatSync(path).isSymbolicLink(), `Symlink forbidden: ${page.source}`)
    const value = read(path)
    scan(value, page.source)
    for (const match of value.matchAll(/https?:\/\/[^\s)"`]+/g)) {
      const url = new URL(match[0])
      requireThat(url.protocol === 'https:' && !url.username && !url.password && manifest.externalHosts.includes(url.hostname), `Unapproved URL in ${page.source}`)
    }
    requireThat(!/^\s*(?:import|export|---|\+\+\+)\b/m.test(value) && !/[<>]|\{[^\n]*\}/.test(value) && !value.startsWith('---') && !value.startsWith('+++'), `Executable markup or frontmatter forbidden: ${page.source}`)
    const tree = parser.parse(value)
    const slugger = new GithubSlugger()
    const headings = new Set()
    walk(tree, node => { if (node.type === 'heading') headings.add(slugger.slug(text(node))) })
    routes.set(page.route, { tree, headings, value, page })
    selected.add(page.source)
    requireThat(page.evidence.length > 0, `Missing evidence: ${page.source}`)
    for (const evidence of page.evidence) {
      requireThat(!evidence.includes('..') && !evidence.startsWith('/') && existsSync(join(repo, evidence)), `Missing evidence: ${evidence}`)
    }
  }
  for (const path of files(join(root, 'content'))) requireThat(selected.has(relative(root, path)), `Unreviewed content: ${path}`)
  for (const [route, { tree }] of routes) {
    const definitions = new Map()
    walk(tree, node => { if (node.type === 'definition') definitions.set(node.identifier, node.url) })
    walk(tree, node => {
      if (!['link', 'image', 'linkReference', 'imageReference'].includes(node.type)) return
      const url = node.url ?? definitions.get(node.identifier)
      requireThat(url, `Unresolved reference in ${route}`)
      if (url.startsWith('mailto:')) {
        requireThat(url === `mailto:${manifest.contact}`, `Unapproved contact: ${url}`)
      } else if (url.startsWith('https://')) {
        requireThat(manifest.externalHosts.includes(new URL(url).hostname), `Unapproved external link: ${url}`)
      } else {
        requireThat(url.startsWith('/') || url.startsWith('#'), `Noncanonical local link: ${url}`)
        const target = new URL(url, `https://docs.invalid${route}`)
        const entry = routes.get(target.pathname)
        requireThat(entry && !target.search, `Missing page: ${url}`)
        requireThat(!target.hash || entry.headings.has(decodeURIComponent(target.hash.slice(1))), `Missing heading: ${url}`)
      }
    })
  }
  console.log(`docs: ${routes.size} approved pages; source, evidence and links passed`)
  return routes
}

function prepare(routes) {
  const staging = join(root, '.published')
  rmSync(staging, { recursive: true, force: true })
  rmSync(join(root, 'dist'), { recursive: true, force: true })
  mkdirSync(join(staging, 'pages'), { recursive: true })
  copyFileSync(join(root, 'theme.css'), join(staging, 'pages', '_root.css'))
  const robots = process.env.DOCS_BASE ? 'robots: noindex, follow\n' : ''
  for (const [route, { value, page }] of routes) writeFileSync(join(staging, 'pages', `${route === '/' ? 'index' : route.slice(1)}.md`), `---\nshowAskAi: false\nshowFeedback: false\n${robots}${page.headTitle ? `title: ${JSON.stringify(page.headTitle)}\n` : ''}description: ${JSON.stringify(page.description)}\n---\n${value}`)
}

function output() {
  const publicDir = join(root, 'dist/public')
  requireThat(existsSync(publicDir), 'Build the static site first')
  const markdown = manifest.pages.map(page => `${page.route === '/' ? 'index' : page.route.slice(1)}.md`)
  const allowed = new Set([...manifest.output.pages, ...manifest.output.agentFiles, ...manifest.output.rscFiles, ...markdown.map(name => `assets/md/${name}`)])
  const emitted = new Set()
  let bytes = 0
  for (const path of files(publicDir)) {
    const name = relative(publicDir, path)
    requireThat(!name.endsWith('.map'), `Source map forbidden: ${name}`)
    requireThat(allowed.has(name) || /^assets\/[A-Za-z0-9_.-]+-[A-Za-z0-9_-]+\.(?:js|css|woff2?|wasm)$/.test(name) || /^assets\/search-index-[a-f0-9]{12}\.json$/.test(name), `Unapproved output file: ${name}`)
    const data = readFileSync(path)
    scan(data.toString('utf8'), name)
    emitted.add(name)
    bytes += data.length
  }
  const rootOnly = process.env.DOCS_BASE ? ['robots.txt', 'sitemap.xml'] : []
  for (const name of allowed) requireThat(emitted.has(name) || rootOnly.includes(name), `Expected output missing: ${name}`)
  requireThat(bytes < 25_000_000, 'Static output exceeds 25 MB budget')
  console.log(`docs: ${emitted.size} output files scanned; ${(bytes / 1_000_000).toFixed(2)} MB; publication allowlist passed`)
}

const mode = process.argv[2]
requireThat(['source', 'prepare', 'finish', 'check'].includes(mode), 'Use source, prepare, finish or check')
const routes = source()
if (mode === 'prepare') prepare(routes)
if (mode === 'finish') {
  for (const route of routes.keys()) {
    const name = `${route === '/' ? 'index' : route.slice(1)}.md`
    copyFileSync(join(root, 'dist/public/assets/md', name), join(root, 'dist/public', name))
  }
}
if (mode === 'check' || mode === 'finish') output()
