const releasedVersion = /^\/v\d+\.\d+\.\d+(?:\/|$)/

export default {
  async fetch(request, env) {
    const headers = new Headers({
      'Cache-Control': 'private, no-store, no-transform',
      'X-Content-Type-Options': 'nosniff',
      'Referrer-Policy': 'no-referrer',
      'Strict-Transport-Security': 'max-age=31536000',
    })
    const url = new URL(request.url)
    if (releasedVersion.test(url.pathname)) headers.set('X-Robots-Tag', 'noindex')
    if (url.hostname === 'vp-docs.gregthegreek.com') {
      url.hostname = 'docs.vp.gregthegreek.com'
      url.protocol = 'https:'
      headers.set('Location', url.href)
      return new Response(null, { status: 308, headers })
    }
    if (url.protocol !== 'https:' && !['localhost', '127.0.0.1'].includes(url.hostname)) {
      url.protocol = 'https:'
      headers.set('Location', url.href)
      return new Response(null, { status: 308, headers })
    }
    if (url.pathname === '/next' || url.pathname.startsWith('/next/')) {
      url.pathname = url.pathname.slice('/next'.length) || '/'
      headers.set('Location', url.href)
      return new Response(null, { status: 308, headers })
    }
    const assetRequest = new Request(request)
    assetRequest.headers.delete('Authorization')
    let asset = await env.ASSETS.fetch(assetRequest)
    const location = asset.headers.get('Location')
    if (asset.status >= 300 && asset.status < 400 && location && new URL(location, url).pathname === `${url.pathname}/`) {
      url.pathname += '/'
      asset = await env.ASSETS.fetch(new Request(url, assetRequest))
    }
    const response = new Response(asset.body, asset)
    for (const [name, value] of headers) response.headers.set(name, value)
    response.headers.delete('Set-Cookie')
    return response
  },
}
