import assert from 'node:assert/strict'
import { createHash } from 'node:crypto'
import { readdir, readFile } from 'node:fs/promises'
import { extname, join, relative } from 'node:path'

const base = new URL(process.argv[2] ?? 'http://localhost:32169')
assert(base.protocol === 'https:' || ['localhost', '127.0.0.1'].includes(base.hostname))
const root = new URL(`${process.env.DOCS_OUTPUT ?? '../dist/public'}/`, import.meta.url)
const files = await readdir(root, { recursive: true, withFileTypes: true })
const paths = files.filter(file => file.isFile()).map(file => relative(root.pathname, join(file.parentPath, file.name)))
assert(paths.length > 0, 'Build the approved docs before checking the host')
const renderTypes = {
  '.html': /^text\/html(?:;|$)/,
  '.css': /^text\/css(?:;|$)/,
  '.js': /^(?:application|text)\/javascript(?:;|$)/,
}
const releasedVersion = /^\/?v\d+\.\d+\.\d+(?:\/|$)/
const protectedHeaders = (response, path = '/') => {
  assert.equal(response.headers.get('cache-control'), 'private, no-store, no-transform')
  assert.equal(response.headers.get('x-robots-tag'), releasedVersion.test(path) ? 'noindex' : null, `Indexing: ${path}`)
  assert.equal(response.headers.get('www-authenticate'), null)
}
const queue = [...paths]
let checked = 0
await Promise.all(Array.from({ length: 8 }, async () => {
  while (queue.length) {
    const path = queue.shift()
    for (const headers of [{}, { Authorization: 'Basic d3Jvbmc6d3Jvbmc=' }]) {
      const response = await fetch(new URL(path, base), { headers })
      assert.equal(response.status, 200, `Public ${path}`)
      protectedHeaders(response, path)
      const renderType = renderTypes[extname(path)]
      if (renderType) assert.match(response.headers.get('content-type') ?? '', renderType, `Renderable ${path}`)
      const hash = bytes => createHash('sha256').update(bytes).digest('hex')
      assert.equal(hash(Buffer.from(await response.arrayBuffer())), hash(await readFile(new URL(path, root))), `Asset bytes: ${path}`)
    }
    checked++
  }
}))
for (const method of ['HEAD', 'OPTIONS', 'POST']) {
  const response = await fetch(new URL('/start.md', base), { method, redirect: 'manual' })
  assert.equal(response.status, method === 'HEAD' ? 200 : 405, method)
  protectedHeaders(response)
  await response.arrayBuffer()
}
for (const path of ['/', '/start', '/grants', '/integrations', '/security', '/compare', '/help', '/start/', '/not-a-page', '/assets/not-a-file.js']) {
  const response = await fetch(new URL(path, base), { headers: { 'X-Forwarded-User': 'vp' }, redirect: 'manual' })
  assert.equal(response.status, path.includes('not-a-') ? 404 : 200, path)
  protectedHeaders(response, path)
  await response.arrayBuffer()
}
for (const [alias, target] of [['/next', '/'], ['/next/', '/'], ['/next/grants?from=old#limits', '/grants?from=old']]) {
  const response = await fetch(new URL(alias, base), { redirect: 'manual' })
  assert.equal(response.status, 308, `Alias: ${alias}`)
  assert.equal(response.headers.get('location'), new URL(target, base).href, `Alias keeps path and query: ${alias}`)
  protectedHeaders(response)
  await response.arrayBuffer()
}
if (base.hostname === 'docs.vp.gregthegreek.com') {
  for (const path of ['/', '/grants?from=old&label=a%20b', '/start.md', '/assets/not-a-file.js']) {
    const destination = new URL(path, base)
    const previous = new URL(destination)
    previous.hostname = 'vp-docs.gregthegreek.com'
    const response = await fetch(previous, { redirect: 'manual' })
    assert.equal(response.status, 308, `Old hostname: ${path}`)
    assert.equal(response.headers.get('location'), destination.href, `Redirect preserves path and query: ${path}`)
    protectedHeaders(response)
    await response.arrayBuffer()
  }
}
console.log(`docs hosting: ${checked} public files matched build bytes with and without Authorization; headers, methods and routes passed`)
