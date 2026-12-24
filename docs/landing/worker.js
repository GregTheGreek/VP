import { board, feedbackPost } from './feedback.js'

const installer = 'https://raw.githubusercontent.com/GregTheGreek/VP/main/install/get.sh'

const pageHeaders = {
  'Content-Security-Policy': "default-src 'none'; style-src 'unsafe-inline'; font-src 'self'; img-src 'self'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'",
  'X-Content-Type-Options': 'nosniff',
  'X-Frame-Options': 'DENY',
  'Referrer-Policy': 'strict-origin-when-cross-origin',
  'Strict-Transport-Security': 'max-age=31536000',
}

export default {
  async fetch(request, env) {
    const url = new URL(request.url)
    const readOnly = request.method === 'GET' || request.method === 'HEAD'
    if (url.pathname === '/install') {
      if (!readOnly) return new Response('GET or HEAD\n', { status: 405, headers: { Allow: 'GET, HEAD' } })
      return new Response(null, { status: 302, headers: { Location: installer, 'Cache-Control': 'no-store' } })
    }
    if (url.pathname === '/feedback') return feedbackPost(request, env)
    if (url.pathname === '/admin/feedback') return board(request, env)
    if (url.pathname === '/admin') return Response.redirect(`${url.origin}/admin/feedback`, 302)
    if (!readOnly) return new Response('GET or HEAD\n', { status: 405, headers: { Allow: 'GET, HEAD' } })
    const asset = await env.ASSETS.fetch(request)
    const response = new Response(asset.body, asset)
    for (const [name, value] of Object.entries(pageHeaders)) response.headers.set(name, value)
    return response
  },
}
