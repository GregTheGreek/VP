# VP website

The landing page at [vp.gregthegreek.com](https://vp.gregthegreek.com). It's one static page, `public/index.html`, with its fonts in `public/fonts/`, served by the `vp-landing` Cloudflare Worker (`worker.js`). The Worker adds security headers to every page and answers `/install` with a `302` to [`install/get.sh`](../../install/get.sh) on `main`, so `curl -fsSL https://vp.gregthegreek.com/install | sh` installs the newest release. Every other path is a static file or a 404, and only `GET` and `HEAD` are allowed.

Run it locally with `npm ci && npm run dev`. Deploy by hand with `npm run build && npm run deploy`, signed in to Cloudflare or with `CLOUDFLARE_API_TOKEN` and `CLOUDFLARE_ACCOUNT_ID` set. No workflow deploys it. The docs site is separate: see [`../site/README.md`](../site/README.md).

The fonts are Archivo and DM Mono under the SIL Open Font License (`public/fonts/OFL.txt`).
