const enc = new TextEncoder()
const dec = (b) => new TextDecoder().decode(b)
const base64 = (s) => Uint8Array.from(atob(s), (c) => c.charCodeAt(0))
const unbase64url = (s) => base64(s.replace(/-/g, '+').replace(/_/g, '/') + '==='.slice((s.length + 3) % 4))
const escapeHtml = (s) => String(s).replace(/[&<>"']/g, (c) => `&#${c.charCodeAt(0)};`)
const minute = (iso) => `${iso.slice(0, 16).replace('T', ' ')} UTC`
const reply = (status, message) => new Response(`${message}\n`, { status, headers: { 'Content-Type': 'text/plain; charset=utf-8', 'Cache-Control': 'no-store' } })

const FEEDBACK_MAX_BODY = 4096
const FEEDBACK_CAPS = { kind: 20, agent: 40, os: 40, arch: 40, vp_version: 40, error: 300, tried: 500, would_help: 500, note: 1000 }
const FEEDBACK_TEXT = ['error', 'tried', 'would_help', 'note']
const KINDS = ['blocker', 'friction', 'idea', 'works']
const LIMITS = [['hour', 3600, 10], ['day', 86400, 30]]
const DAILY_CEILING = 500
const STATUSES = { new: 'New', seen: 'Seen', fixed: 'Fixed', wontfix: "Won't fix" }
const CLOSED = ['fixed', 'wontfix']
const FIELD_LABELS = { error: 'Error', tried: 'Tried', would_help: 'Would help', note: 'Note' }

const KEEP_HOSTS = ["anthropic.com", "openai.com", "vp.gregthegreek.com", "tailscale.com", "1password.com", "github.com", "githubusercontent.com"]
const FILE_NAME = /\.(sh|md|toml|json|ya?ml|rs|js|mjs|ts|py|txt|env|log|plist|service|conf|crt|key|pem|sha256|html|lock|app|zip|tar|gz)$/i
const VP_SECRETS = { vpt: "tester token", vpf: "feedback key", vpm: "machine token", vpe: "enrollment code", vpd: "diagnostic key" }
const PROVIDER_PREFIX = String.raw`\b(?:sk-ant-|sk-proj-|sk-|sk_live_|sk_test_|rk_live_|rk_test_|pk_live_|ghp_|gho_|ghs_|ghu_|ghr_|github_pat_|xox[abposr]-|glpat-|npm_|AIza)`
const KEYISH_CHUNK = String.raw`(?=[A-Za-z0-9_+\/=-]*(?:\d|[A-Za-z0-9][A-Z]))[A-Za-z0-9_+\/=-]{2,}`
const PROVIDER_KEY = new RegExp(`${PROVIDER_PREFIX}[A-Za-z0-9_-]{12,}`, "g")
const SPLIT_PROVIDER_KEY = new RegExp(`${PROVIDER_PREFIX}[A-Za-z0-9_-]{2,}(?:[ \\t]+${KEYISH_CHUNK}){2,}`, "g")

const NAMED_SECRET = /\b([A-Za-z0-9_.-]*(?:key|token|secret|passw(?:or)?d|pass|pwd|credential|auth)[A-Za-z0-9_.-]*)(["']?\s*[:=]\s*)("[^"\n]*"|'[^'\n]*'|[^\s;,{}\["'][^\s;,}"']*(?:[ \t]+[^\s;,}"']+)*)/gi
const SECRET_FLAG = /(\s--?(?:password|passwd|passphrase|pass|pwd|token|secret|api-key|apikey)(?:=|[ \t]+)|\bpass(?:word|phrase)[ \t]+(?:is|was|=)?[ \t]*)("[^"\n]*"|'[^'\n]*'|[^\s;,{}\["'][^\n;,}"']*)/gi
const MYSQL_PASSWORD = /(\b(?:mysql|mysqldump|mysqladmin|mariadb)\b[^\n]*?\s-p)([^\s;,]+)/g
const INVISIBLE = /[\u00AD\u200B-\u200F\u2060-\u2064\uFEFF]/g
const mixed = (p) => /[a-z]/.test(p) && /[A-Z]/.test(p) && /\d/.test(p)
function looksLikeKey(m) {
  if (/^[A-Za-z0-9+\/]{40}={0,2}$/.test(m) && /[+\/]/.test(m) && /[a-z]/.test(m) && /[A-Z]/.test(m)) return true
  const upper = (m.match(/[A-Z]/g) || []).length / m.length
  if (/^[A-Za-z]{24,}$/.test(m) && upper >= 0.25 && upper <= 0.75) return true
  if (!/[A-Za-z]/.test(m) || !/\d/.test(m)) return false
  if (/[+\/]/.test(m) && /[-_]/.test(m)) return Math.max(...m.split(/[-_\/+=]/).map((p) => p.length)) >= 16 && mixed(m)
  if (m.length >= 30 && /[+\/]/.test(m) && mixed(m)) return true
  if (Math.max(...m.split(/[-_]/).map((p) => p.length)) >= 12 && !/\//.test(m)) return true
  return m.length >= 20 && mixed(m) && m.split(/[\/+=_-]/).filter((p) => p.length >= 4 && /\d/.test(p)).length >= 2
}
const HYPHENS = /[\u2010-\u2015\u2212\uFE58\uFE63\uFF0D]/g

const CREDENTIAL_KINDS = ["API key", "AWS key", "long string", "secret", "token", "bearer token", "1Password token", "1Password Secret Key", ...Object.values(VP_SECRETS)]
const removedAs = (kind, credential = false, out) => () => ({ kind, credential, out })
const SCRUB = [
  [/-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----[\s\S]*?(?:-----END [A-Z0-9 ]*PRIVATE KEY-----|$)/g, removedAs("private key", true)],
  [/\b(?:Bearer|Basic)\s+[^\s"'`]+/gi, removedAs("bearer token", true)],
  [NAMED_SECRET, (m, name, sep, value) => {
    if (/^["']?\[removed/.test(value)) return null
    const quote = /^["']/.test(value) ? value[0] : ""
    const rest = quote || /pass|pwd/i.test(name) ? "" : value.replace(/^\S+/, "")
    return { kind: "secret", credential: true, out: `${name}${sep}${quote}[removed: secret]${quote}${rest}` }
  }],
  [SECRET_FLAG, (m, flag, value) => (/^["']?\[removed/.test(value) ? null : { kind: "secret", credential: true, out: `${flag}[removed: secret]` })],
  [MYSQL_PASSWORD, (m, command) => ({ kind: "secret", credential: true, out: `${command}[removed: secret]` })],
  [/\bA\d-[A-Z0-9]{6}(?:-[A-Z0-9]{5,6}){4,5}\b/gi, removedAs("1Password Secret Key", true)],
  [/\b(vp[tfmed])_[A-Za-z0-9_-]{8,}/g, (m, p) => ({ kind: VP_SECRETS[p], credential: true })],
  [/\bops_[A-Za-z0-9_.-]{16,}/g, removedAs("1Password token", true)],
  [/\bop:\/\/[^\/\n"'`<>]+(?:\/[^\/\n"'`<>]+)?(?:\/[^\s"'`<>]+)?/g, removedAs("1Password reference")],
  [/\bph_[A-Za-z0-9_-]{8,}/g, removedAs("placeholder")],
  [SPLIT_PROVIDER_KEY, removedAs("API key", true)],
  [PROVIDER_KEY, removedAs("API key", true)],
  [/\b(?:AKIA|ASIA)[A-Z0-9]{12,}\b/g, removedAs("AWS key", true)],
  [/\beyJ[A-Za-z0-9_-]{6,}\.[A-Za-z0-9_-]{6,}\.[A-Za-z0-9_-]*/g, removedAs("token", true)],
  [/\b[a-z][a-z0-9+.-]*:\/\/[^\s\/@:]+:[^\s\/@]+@/gi, removedAs("URL with a password", true)],
  [/[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*\.[A-Za-z]{2,}/g, removedAs("email address")],
  [/(?:\/Users\/|\/home\/)[^\/\s"'`]+/g, removedAs("username", false, "~")],
  [/\b[A-Za-z]:\\Users\\[^\\\s"'`]+/g, removedAs("username", false, "~")],
  [/\b(?:\d{1,3}\.){3}\d{1,3}\b/g, removedAs("IP address")],
  [/(?<![\w:])(?:[0-9a-f]{0,4}:){2,7}[0-9a-f]{0,4}(?![\w:])/gi, (m) =>
    (m.includes("::") || m.split(":").length >= 5) && /[0-9a-f]/i.test(m) ? { kind: "IP address" } : null],
  [/\b(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z][a-z0-9-]*[a-z0-9]\b/gi, (m) => {
    const host = m.toLowerCase()
    if (host.endsWith(".ts.net")) return { kind: "tailnet name" }
    if (FILE_NAME.test(host) || KEEP_HOSTS.some((h) => host === h || host.endsWith("." + h))) return null
    return { kind: "hostname" }
  }],
  [/[A-Za-z0-9_+\/=-]{20,}/g, (m) => (looksLikeKey(m) ? { kind: "long string", credential: true } : null)],
  [/(?:[A-Za-z0-9_+\/=-]{8,}[ \t]+)+[A-Za-z0-9_+\/=-]{4,}/g, (m) => {
    const parts = m.split(/[ \t]+/)
    return parts.every(mixed) || (parts.join("").length >= 24 && parts.filter(mixed).length >= 2 && looksLikeKey(parts.join(""))) ? { kind: "long string", credential: true } : null
  }],
  [new RegExp(`\\[removed: ([^\\]]+)\\]((?:[ \\t]+${KEYISH_CHUNK})+)`, "g"), (m, kind) => (CREDENTIAL_KINDS.includes(kind) ? { kind, out: `[removed: ${kind}]` } : null)],
]

function scrub(text, removed) {
  text = text.normalize("NFKC").replace(INVISIBLE, "").replace(HYPHENS, "-")
  for (const [pattern, judge] of SCRUB) {
    text = text.replace(pattern, (...match) => {
      const verdict = judge(...match)
      if (!verdict) return match[0]
      removed.push(verdict)
      return verdict.out ?? `[removed: ${verdict.kind}]`
    })
  }
  return text
}


const fingerprintOf = (f) =>
  [f.kind, f.error ? '' : crypto.randomUUID(), f.error.toLowerCase().replace(/\[removed: [^\]]*\]/g, '…').replace(/\d+/g, '#').replace(/\s+/g, ' ').trim().slice(0, 120)].join('|')

function networkOf(ip) {
  if (!ip.includes(':')) return ip
  const mapped = ip.match(/:(\d{1,3}(?:\.\d{1,3}){3})$/)
  if (mapped) return mapped[1]
  const [head, tail = ''] = ip.toLowerCase().split('::')
  const left = head ? head.split(':') : []
  const right = tail ? tail.split(':') : []
  const groups = ip.includes('::') ? [...left, ...Array(Math.max(0, 8 - left.length - right.length)).fill('0'), ...right] : left
  return groups.slice(0, 4).map((g) => g.replace(/^0+(?=.)/, '')).join(':') + '::/64'
}

async function senderOf(request, env) {
  const key = await crypto.subtle.importKey('raw', enc.encode(env.SENDER_KEY), { name: 'HMAC', hash: 'SHA-256' }, false, ['sign'])
  const mac = new Uint8Array(await crypto.subtle.sign('HMAC', key, enc.encode(networkOf(request.headers.get('cf-connecting-ip') ?? ''))))
  return [...mac.slice(0, 16)].map((b) => b.toString(16).padStart(2, '0')).join('')
}

function readReport(body) {
  if (!body || typeof body !== 'object' || Array.isArray(body)) return { status: 400, message: 'send the report as a JSON object' }
  for (const field of Object.keys(body)) {
    if (!(field in FEEDBACK_CAPS)) return { status: 400, message: `unknown field ${field.slice(0, 40)}: the fields are ${Object.keys(FEEDBACK_CAPS).join(', ')}` }
  }
  const f = {}
  for (const [field, cap] of Object.entries(FEEDBACK_CAPS)) {
    const value = body[field] ?? ''
    if (typeof value !== 'string') return { status: 400, message: `${field} must be a string` }
    if (value.length > cap) return { status: 413, message: `${field} is longer than ${cap} characters: shorten it` }
    f[field] = value.trim()
  }
  if (!KINDS.includes(f.kind)) return { status: 400, message: `kind must be one of ${KINDS.join(', ')}` }
  if (FEEDBACK_TEXT.every((k) => !f[k])) return { status: 400, message: 'say what happened: fill in error, tried, would_help or note' }
  return { fields: f }
}

async function storeReport(env, sender, f) {
  const removed = []
  for (const k of ['agent', 'os', 'arch', 'vp_version', ...FEEDBACK_TEXT]) f[k] = scrub(f[k], removed)
  const fingerprint = fingerprintOf(f)
  const now = Date.now()
  const since = (seconds) => new Date(now - seconds * 1000).toISOString()
  const [inserted] = await env.DB.batch([
    env.DB.prepare(`INSERT INTO feedback (sender, at, kind, agent, os, arch, vp_version, error, tried, would_help, note, fingerprint, removed)
    SELECT ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?
    WHERE (SELECT count(*) FROM feedback WHERE sender = ? AND at > ?) < ?
      AND (SELECT count(*) FROM feedback WHERE sender = ? AND at > ?) < ?
      AND (SELECT count(*) FROM feedback WHERE at > ?) < ?`)
      .bind(sender, new Date(now).toISOString(), f.kind, f.agent, f.os, f.arch, f.vp_version, f.error, f.tried, f.would_help, f.note, fingerprint, removed.length,
        ...LIMITS.flatMap(([, seconds, limit]) => [sender, since(seconds), limit]), since(86400), DAILY_CEILING),
    env.DB.prepare("UPDATE feedback_groups SET status = 'new' WHERE fingerprint = ? AND status = 'fixed' AND changes() = 1").bind(fingerprint),
  ])
  if (inserted.meta.changes) return { id: inserted.meta.last_row_id, removed }
  for (const [name, seconds, limit] of LIMITS) {
    const n = await env.DB.prepare('SELECT count(*) AS n FROM feedback WHERE sender = ? AND at > ?').bind(sender, since(seconds)).first('n')
    if (n >= limit) return { status: 429, message: `your network sent ${limit} reports in the last ${name}; they're all with the maintainer, so don't send more now` }
  }
  return { status: 429, message: 'feedback is full for today; try again tomorrow' }
}

function receipt({ id, removed }) {
  const kinds = [...new Set(removed.map((r) => r.kind))]
  const secrets = [...new Set(removed.filter((r) => r.credential).map((r) => r.kind))]
  return [
    `received report ${id}. Only the VP maintainer can read it.`,
    kinds.length ? `removed before storing: ${kinds.join(', ')}` : 'nothing needed removing',
    secrets.length ? `Something that looked like a ${secrets.join(' or ')} was removed and not stored. If it was real, it is in your chat history now: tell the user to rotate it.` : '',
  ].filter(Boolean).join('\n')
}

export async function feedbackPost(request, env) {
  if (request.method !== 'POST') return reply(405, 'POST a JSON report: see https://docs.vp.gregthegreek.com')
  if (Number(request.headers.get('content-length') || 0) > FEEDBACK_MAX_BODY) return reply(413, `a report is at most ${FEEDBACK_MAX_BODY} bytes`)
  const text = await request.text()
  if (enc.encode(text).length > FEEDBACK_MAX_BODY) return reply(413, `a report is at most ${FEEDBACK_MAX_BODY} bytes`)
  let body
  try {
    body = JSON.parse(text)
  } catch {
    return reply(400, 'send the report as JSON')
  }
  const read = readReport(body)
  if (!read.fields) return reply(read.status, read.message)
  const stored = await storeReport(env, await senderOf(request, env), read.fields)
  return stored.id ? reply(200, receipt(stored)) : reply(stored.status, stored.message)
}

async function accessOwner(request, env) {
  if (!env.ACCESS_TEAM || !env.ACCESS_AUD || !env.ADMIN_EMAIL) return false
  try {
    const [h, p, s, extra] = (request.headers.get('cf-access-jwt-assertion') || '').split('.')
    if (extra !== undefined) return false
    const header = JSON.parse(dec(unbase64url(h)))
    const claims = JSON.parse(dec(unbase64url(p)))
    if (header.alg !== 'RS256') return false
    const certs = await (await fetch(`${env.ACCESS_TEAM}/cdn-cgi/access/certs`)).json()
    const jwk = certs.keys.find((k) => k.kid === header.kid && k.kty === 'RSA')
    if (!jwk) return false
    const algorithm = { name: 'RSASSA-PKCS1-v1_5', hash: 'SHA-256' }
    const key = await crypto.subtle.importKey('jwk', { kty: 'RSA', n: jwk.n, e: jwk.e, alg: 'RS256', ext: true }, algorithm, false, ['verify'])
    if (!(await crypto.subtle.verify(algorithm, key, unbase64url(s), enc.encode(`${h}.${p}`)))) return false
    const now = Date.now() / 1000
    return (
      claims.iss === env.ACCESS_TEAM &&
      [].concat(claims.aud).includes(env.ACCESS_AUD) &&
      claims.exp > now &&
      !(claims.nbf > now + 60) &&
      String(claims.email).toLowerCase() === env.ADMIN_EMAIL.toLowerCase()
    )
  } catch {
    return false
  }
}

const BOARD_GROUPS = `SELECT f.fingerprint, f.kind, count(*) AS reports, count(DISTINCT f.sender) AS senders, max(f.at) AS last,
  coalesce(g.status, 'new') AS status,
  (SELECT error FROM feedback WHERE fingerprint = f.fingerprint AND error != '' ORDER BY id DESC LIMIT 1) AS error
  FROM feedback f LEFT JOIN feedback_groups g ON g.fingerprint = f.fingerprint
  GROUP BY f.fingerprint ORDER BY f.kind != 'blocker', reports DESC, last DESC`
const BOARD_REPORTS = 'SELECT * FROM feedback ORDER BY id DESC LIMIT 500'
const summary = (r) => r.error || r.note || r.would_help || r.tried

function boardReport(r) {
  const meta = [r.agent, [r.os, r.arch].filter(Boolean).join(' '), r.vp_version, r.removed ? `${r.removed} removed` : ''].filter(Boolean).map(escapeHtml).join(' · ')
  return `<div class="report"><p class="meta"><b>#${r.id}</b> · ${minute(r.at)}${meta ? ` · ${meta}` : ''}</p>
<dl>${FEEDBACK_TEXT.filter((k) => r[k]).map((k) => `<dt>${FIELD_LABELS[k]}</dt><dd>${escapeHtml(r[k])}</dd>`).join('')}</dl>
<form method="post" action="/admin/feedback"><input type="hidden" name="action" value="delete"><input type="hidden" name="id" value="${r.id}"><button type="submit" class="delete">Delete</button></form></div>`
}

const BOARD_STYLE = `@font-face { font-family: Archivo; src: url(/fonts/archivo.woff2) format("woff2"); font-weight: 100 900; }
@font-face { font-family: "DM Mono"; src: url(/fonts/dm-mono-400.woff2) format("woff2"); font-weight: 400; }
:root { color-scheme: light dark; --bg: #f2f2f2; --surface: #fff; --fg: #0d0d0d; --muted: #424242; --dim: #5d5d5d; --line: #d7d7d7; --fill: #0d0d0d; --on-fill: #fff; --danger: #b42318; --sans: Archivo, ui-sans-serif, system-ui, sans-serif; --mono: "DM Mono", ui-monospace, Menlo, monospace; }
@media (prefers-color-scheme: dark) { :root { --bg: #0d0d0d; --surface: #181818; --fg: #f2f2f2; --muted: #b7b7b7; --dim: #929292; --line: #333; --fill: #f2f2f2; --on-fill: #0d0d0d; --danger: #ff8a7a; } }
* { box-sizing: border-box; }
body { margin: 0; background: var(--bg); color: var(--fg); font: 15px/1.45 var(--sans); }
main { max-width: 1248px; margin: 0 auto; padding: 24px 56px 96px; }
.brand { color: var(--dim); margin: 0 0 32px; }
.brand b { color: var(--fg); font-size: 22px; }
h1 { font: 700 48px/1 var(--sans); letter-spacing: -0.03em; margin: 0 0 24px; }
.tabs { display: flex; gap: 8px; }
.tabs a { font: 600 14px var(--sans); padding: 8px 14px; border: 1px solid var(--line); border-radius: 8px; background: var(--surface); color: var(--muted); text-decoration: none; }
.tabs a[aria-current] { background: var(--fill); color: var(--on-fill); border-color: var(--fill); }
.group { border-bottom: 1px solid var(--line); }
.group:first-of-type { border-top: 1px solid var(--line); margin-top: 24px; }
summary { display: grid; grid-template-columns: 80px 1fr auto auto 70px; gap: 12px; align-items: start; padding: 12px 0; cursor: pointer; list-style: none; }
summary::-webkit-details-marker { display: none; }
.kind { font: 11.5px var(--mono); padding: 2px 7px; border: 1px solid var(--line); border-radius: 6px; justify-self: start; }
.kind.blocker { color: var(--danger); border-color: var(--danger); }
.err { font: 13px var(--mono); overflow-wrap: anywhere; white-space: pre-wrap; }
.n, .last, .status { white-space: nowrap; color: var(--dim); font-size: 13px; }
.body { background: var(--surface); border: 1px solid var(--line); border-radius: 12px; padding: 24px; margin: 0 0 14px; }
.report { border-bottom: 1px solid var(--line); padding: 0 0 10px; margin: 0 0 10px; }
.meta { font-size: 13px; color: var(--dim); margin: 0 0 4px; }
.meta b { color: var(--fg); font: 13px var(--mono); }
dl { display: grid; grid-template-columns: 92px 1fr; gap: 2px 10px; margin: 0; font-size: 14px; }
dt { color: var(--dim); }
dd { margin: 0; white-space: pre-wrap; overflow-wrap: anywhere; min-width: 0; }
form { margin: 6px 0 0; display: flex; gap: 8px; }
button, select { font: 600 13px var(--sans); padding: 8px 12px; border: 1px solid var(--line); border-radius: 8px; background: var(--surface); color: var(--fg); cursor: pointer; }
button.delete { color: var(--danger); }
.muted { color: var(--muted); }
@media (max-width: 760px) { main { padding: 20px 20px 56px; } summary { grid-template-columns: 70px 1fr; } .n, .last { display: none; } }`

function boardPage(groups, reports, closed) {
  const shown = groups.filter((g) => CLOSED.includes(g.status) === closed)
  const open = groups.filter((g) => !CLOSED.includes(g.status)).length
  const rows = shown.map((g) => {
    const mine = reports.filter((r) => r.fingerprint === g.fingerprint)
    return `<details class="group">
<summary><span class="kind ${escapeHtml(g.kind)}">${escapeHtml(g.kind)}</span><span class="err">${escapeHtml(g.error || summary(mine[0] ?? {}) || '')}</span><span class="n">${g.reports} from ${g.senders}</span><span class="last">${minute(g.last)}</span><span class="status">${STATUSES[g.status] ?? escapeHtml(g.status)}</span></summary>
<div class="body">${mine.map(boardReport).join('\n')}
<form method="post" action="/admin/feedback">
<input type="hidden" name="action" value="update"><input type="hidden" name="fingerprint" value="${escapeHtml(g.fingerprint)}">
<select name="status" aria-label="Status">${Object.entries(STATUSES).map(([v, l]) => `<option value="${v}"${v === g.status ? ' selected' : ''}>${l}</option>`).join('')}</select>
<button type="submit">Save</button>
</form>
</div></details>`
  })
  return `<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="robots" content="noindex">
<title>vp · feedback</title>
<style>${BOARD_STYLE}</style>
</head>
<body>
<main>
<p class="brand"><b>vp.</b> feedback</p>
<h1>Feedback</h1>
<p class="tabs"><a href="/admin/feedback"${closed ? '' : ' aria-current="page"'}>Open ${open}</a> <a href="/admin/feedback?show=closed"${closed ? ' aria-current="page"' : ''}>Closed ${groups.length - open}</a></p>
${rows.join('\n') || '<p class="muted">Nothing here.</p>'}
</main>
</body>
</html>
`
}

const BOARD_HEADERS = {
  'Content-Type': 'text/html; charset=utf-8',
  'Cache-Control': 'no-store',
  'Content-Security-Policy': "default-src 'none'; style-src 'unsafe-inline'; font-src 'self'; base-uri 'none'; form-action 'self'; frame-ancestors 'none'",
  'X-Content-Type-Options': 'nosniff',
  'X-Frame-Options': 'DENY',
  'Referrer-Policy': 'same-origin',
}

export async function board(request, env) {
  if (!(await accessOwner(request, env))) return reply(403, 'this page is only for the owner, signed in through Cloudflare Access')
  const url = new URL(request.url)
  if (request.method === 'POST') {
    if (request.headers.get('origin') !== url.origin) return reply(403, 'a form from another site is refused')
    const form = await request.formData().catch(() => null)
    const action = form?.get('action')
    if (action === 'update') {
      const status = String(form.get('status') ?? '')
      if (!Object.hasOwn(STATUSES, status)) return reply(400, 'status is new, seen, fixed or wontfix')
      await env.DB.prepare(`INSERT INTO feedback_groups (fingerprint, status, updated_at) VALUES (?, ?, ?)
        ON CONFLICT(fingerprint) DO UPDATE SET status = excluded.status, updated_at = excluded.updated_at`)
        .bind(String(form.get('fingerprint') ?? ''), status, new Date().toISOString()).run()
    } else if (action === 'delete') {
      await env.DB.prepare('DELETE FROM feedback WHERE id = ?').bind(Number(form.get('id'))).run()
    } else {
      return reply(400, 'unknown action')
    }
    return new Response(null, { status: 303, headers: { Location: '/admin/feedback', 'Cache-Control': 'no-store' } })
  }
  if (request.method !== 'GET' && request.method !== 'HEAD') return reply(405, 'GET or POST')
  const closed = url.searchParams.get('show') === 'closed'
  const [{ results: groups }, { results: reports }] = await Promise.all([env.DB.prepare(BOARD_GROUPS).all(), env.DB.prepare(BOARD_REPORTS).all()])
  return new Response(boardPage(groups, reports, closed), { headers: BOARD_HEADERS })
}
