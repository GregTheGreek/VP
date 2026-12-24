# VP website

The landing page at [vp.gregthegreek.com](https://vp.gregthegreek.com), served by the `vp-landing` Cloudflare Worker (`worker.js`). It's one static page, `public/index.html`, with its fonts in `public/fonts/`. Beside it are the files search engines and AI assistants read: `robots.txt` (every crawler allowed, `/admin` and `/feedback` excluded, content signals that allow search, AI answers and AI training), `sitemap.xml`, `llms.txt` (a short summary pointing to the docs' own `llms.txt`), `favicon.svg` and `og.png`, the 1200×630 preview image that links to the site and the docs show. The page's head carries its description, canonical URL, Open Graph tags and schema.org `SoftwareApplication` data; keep them true to the page when its copy changes. The Worker also answers three routes:

- `/install` redirects (`302`) to [`install/get.sh`](../../install/get.sh) on `main`, so `curl -fsSL https://vp.gregthegreek.com/install | sh` installs the newest release.
- `POST /feedback` takes a problem report from anyone, such as a coding agent, without an account or key.
- `/admin/feedback` is the triage board for those reports. Only the owner can open it.

Every other path is a static file or a 404, and pages allow only `GET` and `HEAD`.

## Feedback reports

A report is a JSON object of at most 4 KiB. `kind` is `blocker`, `friction`, `idea` or `works`, and at least one of `error` (300 characters), `tried`, `would_help` (500 each) or `note` (1000) says what happened. `agent`, `os`, `arch` and `vp_version` (40 each) are optional. Any other field is refused.

```sh
curl -fsS https://vp.gregthegreek.com/feedback -H 'content-type: application/json' \
  -d '{"kind":"blocker","agent":"claude-code","vp_version":"0.1.0","error":"vp setup: broker did not start"}'
```

Reports can hold private data, so they stay in the private `vp-feedback` D1 database and go nowhere else. Before storing a report, the Worker removes anything that looks like a key, token, password, 1Password reference, email address, username, IP address or hostname, and the reply lists what it removed. It stores no IP address. Instead, it keys rate limits on an HMAC of the sender's network (the IPv4 address or IPv6 /64) under the `SENDER_KEY` secret: 10 reports an hour and 30 a day per network, and 500 a day in total. Reports with the same kind and error group together on the board, and marking a group fixed reopens it when the error comes back.

The board is behind the Cloudflare Access application "vp feedback admin" on `vp.gregthegreek.com/admin`, which lets in only `ADMIN_EMAIL`. The Worker also checks the Access token's signature, audience (`ACCESS_AUD`) and email itself, so a request that skips Access gets a 403.

## Run and deploy

Run it locally with `npm ci`, then `SENDER_KEY=dev npm run dev`. Create the local tables once with `cf d1 raw <database id> --local --sql "$(cat schema.sql)"`.

Deploy by hand with `npm run build && npm run deploy`, signed in to Cloudflare or with `CLOUDFLARE_API_TOKEN` and `CLOUDFLARE_ACCOUNT_ID` set. No workflow deploys it. `schema.sql` creates the tables and is safe to run again. `SENDER_KEY` is a random secret set once on the Worker: rotating it restarts every network's rate limit. The docs site is separate: see [`../site/README.md`](../site/README.md).

The fonts are Archivo and DM Mono under the SIL Open Font License (`public/fonts/OFL.txt`).
