# Public documentation source

This is the Vocs project for VP's documentation, using the same framework as [Centaur](https://centaur.run). The repository guides above this directory contain internal working documentation.

## Build and review

Use Node.js 22.15 or later and npm:

```sh
cd docs/site
npm ci --ignore-scripts
npm run build
npm run preview
```

`npm run dev` starts the development server instead. The static deliverable is **only `dist/public/`**, never `dist/`, which also contains server and build internals. The build copies Vocs's generated page Markdown to canonical `.md` URLs so a static-only host can serve the agent downloads without server middleware. `llms.txt` and `llms-full.txt` come from the same approved pages. The root build also writes `sitemap.xml`, dated by each source page's last commit, and a `robots.txt` that allows every crawler and points to it; release builds write neither.

## Styling

`theme.css` holds the site's look, using the shared VP design values (the landing page redesign's black, grey and orange palette, light and dark). Staging copies it to `.published/pages/_root.css`, the file Vocs loads after its own styles. It overrides Vocs's theme variables and a few element styles; it adds no markup or scripts. Archivo and DM Mono are self-hosted from the pinned `@fontsource` packages (latin subset only, SIL Open Font License) and come out as hashed `assets/*.woff2` files.

## Cloudflare hosting

`hosting/` serves the approved static output publicly through a dedicated `vp-docs` Worker at `https://docs.vp.gregthegreek.com`. The old `vp-docs.gregthegreek.com` hostname redirects there, preserving the path and query. A sandbox review portal is not the Cloudflare deployment.

Build the docs above first, then package the Worker:

```sh
cd hosting
npm ci --ignore-scripts
npm run build
npm exec cf -- deploy --prebuilt --mode production --dry-run
```

The asset directory is copied from `dist/public/` only. `runWorkerFirst: true` applies the same response headers to every page, asset, Markdown download, search payload and LLM index. HTTP redirects to HTTPS. Responses prohibit caching and intermediary transformations. The latest docs at the root are open to search engines and AI assistants; every `/vX.Y.Z/` copy answers with `X-Robots-Tag: noindex`, so search results and AI answers cite the root instead of a frozen duplicate. A page is served at its canonical address without a trailing slash (`/start`), which is the address in its canonical tag, the sitemap and the sidebar, instead of redirecting to `/start/`. `no-transform` prevents Cloudflare injecting JavaScript Detections into the reviewed HTML, keeping live file bytes verifiable without changing zone-wide bot protection. The Worker strips `Authorization` before forwarding to assets.

The compatibility date is 2026-11-26, the newest date supported by the pinned local Workers runtime. Worker logs and traces are disabled so the docs Worker does not collect access details or credentials.

For a production-equivalent local check, run `npm run preview -- --host 127.0.0.1 --port 32169` after packaging. In a second shell, run `npm run check`. It verifies every public file's response bytes against the build, with and without an `Authorization` header, and covers security headers, non-GET methods and unknown routes. `npm run dev` is for development, not production verification.

## Versions and deployment

The site carries one copy of the docs per version, each a separate Vocs build with its own `basePath`:

| Path | Built from | Banner |
| --- | --- | --- |
| `/` | `main` | none |
| `/vX.Y.Z/` | that tag | names the release and links to the latest docs |

A doc change goes live at `/` as soon as it lands on `main`; it needs no release. The root can therefore describe a feature before a release ships it, so hold back docs for a new feature until its release or say which version it needs. `/next/` is an alias for the root: the Worker redirects `/next/...` to the same path at the root, keeping the query.

`scripts/versions.sh` builds them all into `dist/site/`. Each version builds in its own git worktree with the tooling and `package-lock.json` of its own commit, and passes that commit's source, evidence and output checks. A tag counts only when its tree has `scripts/versions.sh`, so tags from before versioned docs are skipped; pre-release tags such as `v1.0.0-rc.1` are never listed. `DOCS_LATEST_REF` picks the commit for the root (default `HEAD`; the workflow uses `origin/main`). `DOCS_ORIGIN` sets the host the version links point to; for a local preview set it to `http://127.0.0.1:32169`. A plain `npm run build` still builds one unversioned copy into `dist/public/` and deletes `dist/`, including `dist/site/`.

The version menu in the top bar lists `latest (main)` and every release. Vocs only routes inside its own `basePath`, so the menu links are absolute URLs, which Vocs marks as external. A small inline script in `vocs.config.ts` opens same-origin links in the same tab instead of a new one, and keeps the skip-to-content link on the current page, because Vocs leaves the `basePath` off it. A release's own build carries the script from its commit. A version's Markdown downloads and `llms.txt` keep root links such as `/start.md`, which lead to the latest docs.

Every version is rebuilt on every deploy, so a deploy takes about a minute per release on top of the root.

The `docs` workflow (`.github/workflows/docs.yml`) deploys on every push to `main` that changes `docs/site/`, on every `vX.Y.Z` tag push, and on demand. It runs in the `docs` GitHub environment, which holds `CLOUDFLARE_API_TOKEN` (secret) and `CLOUDFLARE_ACCOUNT_ID` (variable); required reviewers on that environment make each deploy wait for the maintainer's approval. The token is an account API token with Workers Editor on the `vp-docs` Worker only, plus Zone › Workers Routes › Read on the `gregthegreek.com` zone, which `cf deploy` reads to check the existing custom domains. It cannot create Workers or change domains, so a change to `domains` in `hosting/cloudflare.config.ts` needs a manual deploy. After deploying, the workflow waits up to a minute for the live root page to match the build, because Cloudflare rolls a new version out over a few seconds, then runs `npm run check` against the live host. A failed live check marks the step failed with a warning but leaves the run green: the deploy has already gone out, and Cloudflare's zone-wide Bot Fight Mode, which no rule can skip, blocks GitHub's runners.

To deploy by hand from `hosting/`, with the CLI authorized: build the versions, then run `DOCS_OUTPUT=../dist/site npm run build`, `npm exec cf -- deploy --prebuilt --mode production --no-provision` and `DOCS_OUTPUT=../dist/site npm run check -- https://docs.vp.gregthegreek.com`. Without `DOCS_OUTPUT`, packaging and the check use the single copy in `dist/public/`.

## Publication boundary

`publication.json` is the default-deny list of source pages, routes, source-of-truth evidence, external link hosts and static output paths. Only the six reviewed Markdown files in `content/` are staged into `.published/pages/`; the build does not copy the repository's guides or runbooks. Extra content files, symlinks, executable markup, unknown local links, missing headings and unapproved external URLs fail the source check. Adding a page requires a reviewed manifest change, including its generated output paths.

The final scan covers every static output file, including HTML, browser bundles, React navigation payloads, the search data they contain, Markdown downloads and LLM indexes. It rejects known credential formats, private IPv4 ranges, tailnet hostnames, selected infrastructure identifiers, source maps and unapproved output paths. Framework asset names must match a narrow generated-file pattern; arbitrary Markdown or HTML under assets is not allowed. The output has a 25 MB ceiling. A clean staging directory and clean build output prevent old pages surviving a build.

Scalar's playground browser bundle contains three upstream-generated example private addresses, listed in `frameworkFixtures`. Those exact string literals are exempt only in that bundle, with their upstream source checksum pinned; any upstream fixture change requires review. Secret and hostname scanning still applies. Numeric SVG path data is not treated as an IPv4 address.

These checks cannot recognise every sensitive fact or invented secret format. They supplement human review, not replace it. Do not include real credentials, infrastructure addresses, user identities or access instructions. Keep security guarantees and limitations in public docs, but leave detailed attack fixtures, recovery procedures, internal test results and administrative runbooks outside this publication set.

## Keep it aligned

Every push CI and local `tests/gate.sh` run performs a locked install, source/link validation, static build and final output scan. `.mjs` files obey the repository's no-comments check. This adds no broker dependency or release build input.

Each manifest page lists the source and existing end-to-end checks that support its claims. When changing those areas, review the matching page in the same change. The automated check verifies that evidence paths exist; it cannot prove prose is semantically current. Installation, pairing, grant replacement, expiry, revocation, health checks and proxy response redaction are exercised by the existing isolated smoke suite. Real provider accounts and installers on live machines are not required for docs validation and must not be used as a shortcut.

Dependencies are pinned in `package-lock.json`. The `toml` override selects 5.0.1 to fix the transitive parser advisories in Vocs's frontmatter dependency. Authored public pages intentionally contain no frontmatter or executable MDX; staging adds fixed metadata that disables AI chat and feedback, sets each page's search description from its `description` in `publication.json` (50 to 160 characters, required), sets the home page's title from `headTitle`, and marks release builds `noindex`. Recheck `npm audit` and build/output compatibility when updating Vocs; do not weaken the publication allowlist to make an upgrade pass.
