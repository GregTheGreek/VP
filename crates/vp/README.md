# VP, the broker

How `vp` (the broker's CLI and server) works, and why, module by module. Paths are relative to this crate unless they start with `crates/`. The machine client is described in [crates/vp-machine/README.md](../vp-machine/README.md). The code carries no comments (see AGENTS.md); this file holds what the code alone does not say.

## What `vp` is

`vp` (src/lib.rs, with `main.rs` only calling `cli::main`) is the control layer over a stock iron-proxy. `cli.rs` holds the command dispatch and usage, `grants.rs` the secrets, machines, grants and the state they live in (`Ctx`), and `proxy_config.rs` the rendering of iron-proxy's YAML. It owns small tab-separated stores in the state directory and renders them into iron-proxy's YAML:

- `secrets.tsv`: secret name -> the password manager reference iron-proxy reads the real value from, `SCHEME:REF` (`store.rs`; 1Password by default). VP never keeps a key's value. A broker from before that rule may still have `file:PATH` or `env:VAR` rows: they keep working, `vp check` fails each one, and `vp store switch` moves them.
- `grants.tsv`: who may use which secret, against which host, methods and paths, until when.
- `machines.tsv`: machine name -> its tailnet IPs (or CIDRs) and its credential (see "Machines and enrollment").
- `allowed.tsv`: hosts added with `vp allow`, one per line.

Every change renders the active grants into iron-proxy's YAML (the base template plus one `secrets` entry per grant) and calls iron-proxy's `POST /v1/reload`. `vp serve` re-renders when a grant expires.

Every command that writes the store (`secret add|rm`, `machine add|rm|import|token`, `grant`, `revoke`, `prune`, `connect refresh|rm`, `allow`, `store use|switch`) holds `$VP_STATE/.lock` until it finishes, and `vp backup` reads under the same lock, so a backup is always consistent. `vp apply` takes it too, except when `VP_NO_RELOAD` is set: that is the form `vp-proxy.service` runs before the proxy starts (`ExecStartPre`), render only, and `vp update` holds the lock while it restarts that unit, so waiting for it would hang the update and its rollback until systemd's start timeout.

## Configuration

Environment variables (paths relative to the working directory):

| Variable | Meaning | Default |
| --- | --- | --- |
| `VP_STATE` | state directory | `.state` |
| `VP_BASE` | iron-proxy YAML template | `iron-proxy.base.yaml` |
| `VP_OUT` | rendered iron-proxy YAML | `$VP_STATE/iron-proxy.yaml` |
| `VP_MGMT` | iron-proxy management address | `127.0.0.1:9092` |
| `IRON_MANAGEMENT_API_KEY` | management bearer token | else read from `$VP_STATE/mgmt-token` |
| `VP_NO_RELOAD` | when set, only render the YAML (for example before the proxy starts) | unset |
| `VP_OP_VAULT` | the 1Password service account's vault; connects `vp op list` and the catalog, and is where `vp connect` keeps OAuth tokens | unset |
| `VP_OP` | the 1Password CLI; it reads `OP_SERVICE_ACCOUNT_TOKEN` itself | `op` |
| `VP_RETAIN` | how long ended grants keep their loud denial | `7d` |
| `VP_UI_URL` | the owner page as the owner opens it (`https://broker.tail4e2c.ts.net`); see "Grant links" | unset |
| `VP_HEALTH_INTERVAL` | seconds between background health samples and cached store checks, 1 to 86400 | `60` |
| `VP_AUDIT_LOG` | iron-proxy's JSON log, read by `vp audit` together with its rotated files | `$VP_STATE/audit.log` |
| `VP_AUDIT_EXPORT_DIR` | private JSONL snapshot directory, outside broker state; enables scheduled exports | unset; `$VP_STATE`'s sibling with `-audit` appended when only a remote destination is configured |
| `VP_AUDIT_EXPORT_TO` | S3-compatible `https://HOST/BUCKET[/PREFIX]` or `s3://BUCKET[/PREFIX]`; enables scheduled uploads; HTTP permitted only on loopback | unset |
| `VP_AUDIT_EXPORT_INTERVAL` | seconds between completed export attempts in `vp serve`, 1 to 2592000 | `3600` |
| `VP_LOG_MAX`, `VP_LOG_KEEP` | `vp log`: rotate at this size (`1048576`, `64K`, `64M`, `2G`, powers of 1024), keep this many rotated files | `64M`, `10` |
| `VP_JSON` | `1`: print errors as `Refusal` JSON on stderr (as `vp list --json` does); a `Refusal` is already JSON, other errors are wrapped as `vp_error` | unset |
| `VP_RUN_AS` | `vp serve` only: `UID:GID` to drop to after start, when started as root (the macOS launchd service; see the owner page's authentication) | unset |
| `VP_BROKER` | the broker's machine endpoint as machines reach it, printed in enrollment instructions; `install/broker.sh` sets it for the owner's `vp` | `http://127.0.0.1:9094` |

`vp run` and `vp serve --listen` settings are described with `endpoint.rs`; `vp list` with `list.rs`.

## Grants

A grant binds one secret to one machine, one host, a set of rules, a header (or SigV4 signing), an environment variable name and an optional expiry. Its fields, as stored in `grants.tsv`:

`vp grant ... --rate N/min --max-requests N` optionally limits a proxied grant's admitted requests. Both numbers are positive integers; omitted limits are unlimited. Passthrough grants refuse these flags. Rate means at most N admissions in the preceding rolling 60 seconds, not calendar minutes. Each authorized, in-rules request charges once before reading the source credential, for both header and SigV4 grants; CONNECT, wrong-machine, revoked, expired and outside-rules requests do not charge. An admitted request still counts if its store or upstream later fails. A request refused by another grant's budget or rules (it carried placeholders of several grants) is not forwarded and releases every charge it made, so refused requests never spend allowance. A rate denial is `credential_rate_limited`; an exhausted total is `credential_max_requests`, both in the shared 403 denial shape. Counts survive config reloads, rejected candidate configs, temporary paused fallback and rule widening. Restarting the proxy resets counts and rate windows; a new grant also starts fresh. Limits live in trailing columns 19 and 20 after the existing optional rule columns, with 0 meaning unlimited. Existing owner and machine JSON read surfaces expose `rate` and `max_requests`; these are configured limits, not remaining allowances.

- `expires`: unix seconds; 0 means no expiry.
- `revoked`: unix seconds when revoked; 0 means not revoked. Revoked grants stay in the store so their placeholders keep failing loudly and are never reused.
- `machine`: the machine the placeholder may be used from. Grants remain machine-scoped; authenticated run sessions distinguish callers in the audit, not in grant permissions. (The fourth column of `grants.tsv` held a per-agent label in older stores; it is written empty and ignored when read.)
- mode: `proxy` (default) or Varlock-style `passthrough`, where `vp run` on the machine gets the real value. Passthrough grants have no placeholder (the column is empty; older stores may hold an unused one), so the proxy never sees them and they are not rendered. `vp revoke` and `vp audit --grant` never match the empty placeholder.
- placement: `header`, or `sigv4` for AWS: the placeholder is the access key ID of the client's SigV4 signature, and the proxy re-signs the request (`aws_auth`) instead of swapping a header.

Rules are host/method/path rules; an empty list means any. A grant's credential is used when any of its rules matches. In `grants.tsv` (and `events.tsv`) rules are two columns, methods and paths: each rule's list is comma-separated and rules are separated by `;` in both columns. They print as `GET,HEAD /*; POST /v1/x,/v1/y`, with `*` for any.

A machine has at most one active grant per variable. A new grant for a variable the machine already has revokes the old grant in the same write (with its `revoked` audit row), so the old placeholder stops working at once; `vp grant` says so, and the owner page's answer names it in `replaces`. Stores written before this rule may hold several active grants for one variable on a machine: `Ctx::grants` (`revoke_replaced`) reads all but the newest as revoked (a newer row supersedes the older one even after it has expired or been revoked, so the older grant never comes back), so the proxy config, `/v1/env`, `vp env`, `vp list` and the owner page agree, and the next write stores the revocation.

### Granting an item's fields together

An item in a password manager (a 1Password login, say) often becomes several secrets: the import adds each hidden field as its own secret. `vp grant A B --machine M` and the owner page's "All of ITEM" choice grant several secrets in one write: one grant per secret, each its own variable (the secret's name in capitals; `--var` and `--placeholder` are refused for several), with the same host, rules and expiry, written with one `issued` row each and one reload. They stay separate grants, so one field can be granted alone or revoked alone. There is no item-level grant: a field the item gains later is imported as a new secret and is not granted until the owner grants it, so a machine never gets a value nobody chose; a field the item loses makes its grant fail at the store (`credential_store_unavailable`) and `vp check` flag the secret.

Without `--host` or `--provider`, a proxied grant takes its host from the item's website (`Store::website`, 1Password's first `urls` entry), cut to the host name. A website on a loopback, private, tailnet or single-label name gives no host (`openapi::internal`), and neither does a scheme other than http or https. The grant still swaps only over HTTPS on port 443.

A proxied grant swaps a placeholder inside a header value, so a website login with no API is granted as its session cookie, not its password: sign in, save the session cookie in the item as a password field, and grant it with `--header Cookie` (the owner page picks `Cookie` for a field named like a cookie or session). A password typed into a login form is in the request body, which the proxy does not read, so a password grant only helps a program that sends it in a header; otherwise it needs passthrough.

### Variable names

One rule, `vp_machine::var_problem` (crates/vp-machine/src/lib.rs), decides which variable names a grant or a schema line may use, in `vp grant`, the owner page's API, `/v1/env`, `vp env` and `vp run`'s schema; the owner page's preview (`RUN_VARS` through `varProblem` in src/ui/app.js, which `tests/smoke.sh` runs under Node, so they stay together and in that order) mirrors it, and `tests/smoke.sh` checks that all three give the same answer and words. A name is allowed when it is a POSIX shell name (letters, digits and `_`, not starting with a digit) of at most 128 characters, and is not:

- one bash sets itself or keeps read-only (`SHELL_VARS`: `_`, `PPID`, `UID` and others), so programs started from bash would never see the grant's value;
- one `vp run` sets itself (`RUN_VARS`: the proxy, CA and catalog variables) or any `VP_*`, which would let a grant redirect the program's proxy or trust;
- one that changes what a program runs, loads or trusts, or where it connects (`hijacks`: `HIJACK_VARS`, `HIJACK_PREFIXES`, and any name ending in `_PROXY`, all compared in capitals so `ld_preload` and `all_proxy` count too). A secret's real value in one of these would run as code or leak: `LD_PRELOAD` makes the loader print it, `BASH_ENV` and `NODE_OPTIONS` run it, `ALL_PROXY` sends traffic around VP's proxy. The families: shells (`PATH`, `HOME`, `ENV`, `BASH_ENV`, `PS4`, `PROMPT_COMMAND`, `IFS`, `ZDOTDIR`, `BASH_FUNC_*`, editors, pagers and askpass programs), dynamic loaders (`LD_*`, `DYLD_*`, `GCONV_PATH`, `GLIBC_TUNABLES`, resolver settings), runtimes (`NODE_OPTIONS`, `NODE_PATH`, `PYTHON*`, `PERL*`, `RUBY*`, Java's option variables, `GEM_*`, `PHPRC`), toolchains (`CC`, `CFLAGS`, `LDFLAGS`, `MAKEFLAGS`, `RUSTC_WRAPPER`, `RUSTFLAGS`, `CARGO_HOME`, `CGO_*`, Go's `GOFLAGS`, `GOTOOLCHAIN`, `GOSUMDB`, `GOINSECURE`, `GOPRIVATE`), package manager config (`NPM_CONFIG_*`, `PIP_CONFIG_FILE`, `PIP_TRUSTED_HOST`, `UV_INSECURE_HOST`), git (`GIT_*`), TLS (`SSL_CERT_DIR`, `SSLKEYLOGFILE`, `OPENSSL_CONF`, `NODE_TLS_REJECT_UNAUTHORIZED`, `CURL_HOME`, `NETRC`), config that runs code or picks endpoints (`XDG_*`, `KUBECONFIG`, `DOCKER_HOST`, `AWS_CONFIG_FILE`, `AWS_ENDPOINT_URL*`), and proxies (`*_PROXY`, `SOCKS_SERVER`). The list is best effort: it can't name every variable some program reads as code, a library, a trust setting or an endpoint (`CARGO_TARGET_<triple>_RUNNER`, `DOTNET_STARTUP_HOOKS`, `GTK_MODULES` and many more get through). Proxied grants carry only a placeholder there, which runs nothing; the risk is a passthrough grant's real value under such a name. Index URLs that carry a credential (`PIP_INDEX_URL`, `UV_INDEX_URL`, `GOPROXY`) stay allowed: holding a URL with a token is what they are for, and the private registry checks use them.

Passthrough grants have a second, narrower rule, because their variable holds the real value: the name must be shaped like a credential (`vp_machine::passthrough_problem`, mirrored by `passthroughProblem` in src/ui/app.js). It must end in `_KEY`, `_TOKEN`, `_SECRET` or `_PASSWORD` (`PASSTHROUGH_SUFFIXES`, which covers `*_API_KEY`), with something before the suffix, or be one of the index URLs in `PASSTHROUGH_NAMES` (`PIP_INDEX_URL`, `PIP_EXTRA_INDEX_URL`, `UV_INDEX_URL`, `UV_EXTRA_INDEX_URL`, `UV_DEFAULT_INDEX`, `GOPROXY`). Case doesn't matter. This is an allowlist because the hijack list can't be complete: no program runs, loads or trusts a variable just because its name ends in `_TOKEN`. Any other name, such as `DATABASE_URL` or `CARGO_TARGET_<triple>_RUNNER`, needs `vp grant --unsafe-passthrough-name`, which says the owner checked that every program on the machine reads it only as a credential. The flag exists only on the CLI, on the broker: the owner page's API refuses it as an unknown field, and machines can't reach either. It never lifts the hijack list, and a proxied grant refuses it. A grant made with it carries `unsafe-name` in the 15th column of `grants.tsv`. A passthrough grant stored before this rule, with a name outside the shapes and no `unsafe-name`, stays in the store but is not released: `/v1/env` answers 403 when `vp run` asks for its value, naming the grant and how to fix it, and logs the refusal; runs that don't ask for it are unaffected. Skipping rather than releasing with a warning is the safer choice, since a warning wouldn't stop the value from running. Proxied grants keep only the hijack list: their variable holds a placeholder, which runs nothing.

`tests/smoke.sh` takes every entry of `HIJACK_VARS` and a name under each prefix from crates/vp-machine/src/lib.rs and checks that `vp grant` and the page's preview refuse each with the same words, so the two lists can't drift.

Without `--var`, a grant takes the preset's variable, else the secret's name in capitals with `-` as `_`; a secret whose name makes no allowed variable (`my.key`) needs `--var`. Grants from before the rule with a refused name stay in the store but are skipped by `/v1/env`, `vp env` and `vp run` (with a message), so none can set `HTTPS_PROXY`; grant them again with `--var`. The fuzz target `names` (src/fuzz.rs) compares the rule with what bash and dash export.

`vp grant` and the owner page share the same code: it checks the flags, then stores the grant, its `issued` audit row first; the caller holds the lock and applies. `vp revoke` and the owner page also share one function, as do `vp revoke --machine` and the owner page's **Revoke machine** (which revokes the machine's token and its active grants). Each revoked grant gets a `revoked` audit row.

`Ctx::save_pruned` is the one writer of `grants.tsv`, in this order: the placeholder hashes into `placeholders.issued`, the `issued` or `widened` row into `events.tsv`, any `revoked` row an ended grant about to be pruned still lacks, the new `grants.tsv`, then the `revoked` row of every ended grant still lacking one; when that last append fails, the proxy config is rewritten and reloaded anyway before the error is returned, so a revoke is never left waiting for `vp serve`'s next pass. A grant is never effective without its `issued` row, and a failed or interrupted write leaves either the old state or the new one. A `revoked` row that a crash or a failed append left out is written by the next grant write, and at the latest before the grant is pruned; until then `vp audit` derives it from the grant's row. An `issued` row left by a write that never reached `grants.tsv` is harmless: nothing was effective. Rewritten files are fsynced before the rename and their directory after it, appended files before the write is reported, and an unterminated last row of `events.tsv` or `placeholders.issued` (a torn append) is ignored by readers and dropped by the next append. This orders the writes and flushes the file system's caches for them; `tests/smoke/42-grant-faults.sh` traces an issue, a replacement, a revoke, a prune and an approved ask with `tests/probes/syscall-trace.c` and requires every created or renamed state file to be fsynced before the rename and its directory after it. That is ordering evidence from the calls, not a power cut: an actual cut of power can't be done in the test environment, so what the file system and the disk do with a flushed write is outside these checks.

### Input validation

Every value that goes into a TSV store or the YAML is checked first; these checks are security-relevant:

- No value may be empty or contain control characters (they would break the TSV stores or the YAML). Methods and paths may not contain `,` or `;`, because those separate list items and rules in the store.
- A rule path must start with `/`: iron-proxy refuses a rule path that doesn't, and with it the whole config (which would block every later revocation from taking effect).
- Hosts may not contain wildcards (`*`, `?`, `[`, `\`). iron-proxy matches hosts as globs and its `*` crosses dots, so `api.github.*` would swap the real key for `api.github.attacker.com`. Grants and `vp allow` name exact hosts.
- A host is a name, optionally with the one port its grant swaps on (`host:8443`), and `http://` in front when the owner opts into sending the real value over plain HTTP. The port must be a decimal number without leading zero that fits in 16 bits and is not 0.
- A header name must be an HTTP token (RFC 9110): iron-proxy would never see any other header, so the grant could swap nothing.

### Hosts, ports and TLS

The real value is swapped only on the grant's port, never on another service on the same host, and only over TLS unless the owner opted into plain HTTP with `http://` (iron-proxy patch 0012):

- `host`: HTTPS on 443
- `host:N`: HTTPS on N
- `http://host[:N]`: plain HTTP on 80 or N

### Removing a secret

`vp secret rm` revokes the secret's active grants. Without its secret, a proxied grant's placeholder would go upstream unswapped and a passthrough grant would fail at `vp run`; revoked, both fail loudly. `vp connect rm` revokes the grants on the connection's secret too, so a connection later made under the same name does not bring them back.

### AWS (SigV4) grants

The secret's value is JSON with `AccessKeyId` and `SecretAccessKey`; the `aws_auth` transform reads both fields from that one secret itself and re-signs only requests signed with the grant's placeholder as access key ID (iron-proxy patch 0005). So the secret's source must be the whole JSON secret, not one field of it. The generated placeholder is shaped like an AWS access key ID (20 characters, `AKIAVP…`), as SDKs expect.

## Placeholders

A proxied grant hands the machine a placeholder instead of the real value; the proxy swaps the real value in only for requests that match the grant. A random placeholder (`new_placeholder`) is `ph_` and 24 hex digits (96 bits), or for SigV4 `AKIAVP` and 14 of A-Z 0-9 (72 bits), the 20 characters of an access key ID that SDKs expect. It encodes nothing about the secret, machine or provider, and each grant has its own.

`placeholder_problem` (src/grants.rs) is VP's contract with the proxy, which finds placeholders by substring in headers and decoded Basic credentials (and, for its deny check, the query and path, percent- and base64-decoded). Every placeholder VP issues, random or `--placeholder`, must:

- be `ph_` and 24 to 128 of A-Z a-z 0-9 `_` `-` (characters no decoder changes), or `AKIAVP` and 14 of A-Z 0-9 for SigV4, and not start `ph_withheld_` (what `vp run` hands out for withheld variables);
- be hard to guess: at least 96 bits by its alphabet (70 for SigV4's fixed shape), at least 8 different characters, none more than a third of them;
- hold no real credential's prefix (`sk_live`, `ghp_`, `AKIA`, `vpm_` and others), so secret scanners and readers never take it for a real key;
- neither contain nor sit inside any placeholder on record, or the proxy's substring match would confuse them;
- never have been issued before. The issued set is the union of three records, so losing one doesn't allow a reissue: `placeholders.issued` (the SHA-256 of every placeholder, written before any grant is pruned), the placeholders in `grants.tsv`, and `events.tsv`, whose rows carry the placeholder's SHA-256 as their last column (empty for passthrough grants; rows written before that column have none). So deleting `placeholders.issued` loses nothing, and `vp restore` copies the replaced state's whole issued set into the restored one, so restoring a backup taken before a placeholder was issued doesn't free it either. `vp restore` holds the state lock while it does this, so a `vp grant` running at the same time lands in the restored state, and it refuses to restore, changing nothing, when it can't read the current state's issued set. What no record can cover: restoring onto a broker that never held the newer state (a new machine) frees placeholders issued after the backup, as does deleting both `placeholders.issued` and `events.tsv`. Random placeholders never collide anyway; this matters only for a reused `--placeholder`. `events.tsv` rows with the extra column can't be read by a `vp` older than this change, so a broker can't be downgraded past it without trimming that column.

The fuzz targets `names` (VP side: shape, overlap, form decoding, YAML quoting, base64) and `iron-proxy-placeholders` (`iron-proxy/fuzz/placeholders_fuzz_test.go`: two machines' placeholders through `deny_tokens` and `secrets`) check this contract. Revoked grants stay in the store (and in the config, for the retention period) so an old placeholder keeps failing loudly.

`vp env <machine>` prints a machine's active proxied placeholders as `KEY=value` lines.

## Retention and pruning

Revoked and expired grants keep failing loudly for a retention period (`VP_RETAIN`, default `7d`), then drop out of the config. Within that period the proxy still knows the grant, and its placeholder is refused with a message saying it was revoked or expired, when, and how to get a new grant. `vp prune` removes ended grants from the store, and `vp grant` and `vp revoke` do so as they rewrite it.

## Machines and enrollment

Every grant is bound to one machine: the proxy rejects its placeholder from any other address, or without that machine's token.

The broker never keeps a machine's token itself. The credential column of `machines.tsv` is one of:

- the SHA-256 of its token (`vpm_…`), once it enrolled;
- `enroll:<SHA-256 of a one-time code>:<expiry>` until it enrolls (`vp machine add`, `vp machine token`): the code (`vpe_…`) works once, from the machine's addresses, for an hour;
- `revoked` after `vp revoke --machine`;
- empty for a machine registered before tokens (rows without a third column), which the broker still knows by its address alone until `vp machine token` enrolls it.

Because only the hash is kept, issuing a token is the one time it exists outside the machine. SHA-256 is implemented in-tree (FIPS 180-4) since the broker is std-only.

`vp machine add` on an existing machine only changes its addresses; it keeps its credential. For a new machine it prints a one-time enrollment code and the command to run on the machine:

    curl -sS -H 'Authorization: Bearer CODE' $VP_BROKER/v1/install | sh
    # or, with vp installed:
    VP_BROKER=... vp enroll CODE

`vp machine token <name>` re-enrolls: it issues a new one-time code, or with `--write FILE` writes a fresh token straight into FILE (for the broker's own machine, which needs no handshake). Either replaces the old token at once. Token files are written with private permissions.

`vp machine rm` revokes the machine's active grants, so a new machine registered under the same name never inherits them, and also forgets the machine's install record, so if it is added again it waits for the installer again on the owner page.

### Authenticating callers

Broker endpoints (`vp run`, the installer, the catalog) identify the caller as the machines registered at the peer address whose token the request carries, as `Authorization: Bearer TOKEN` or Basic with TOKEN as the password (a URL like `http://vp:TOKEN@broker:9094/v1/catalog`). Both must hold: an address without the token, or the token from another address, is refused. A machine registered before tokens is still known by its address alone. For the installer's files and `/v1/enroll`, a machine's unexpired one-time code counts too; elsewhere the code only enrolls. Presented tokens are compared by their SHA-256 against the stored hash. Refusals carry an HTTP status and a message telling the caller what to do (`not_registered`, `credential_wrong_machine`, `token_revoked`, `no_token`, `bad_token`).

## Config rendering for iron-proxy

The base template (`VP_BASE`) must contain five markers, or `vp apply` refuses to render: `{{GRANTS}}` (the `secrets` entries), `{{DENIED}}` (the `deny_tokens` list), `{{CLIENTS}}` (every live machine token's SHA-256, the proxy's tunnel admission list), `{{HOSTS}}` (the host allowlist) and `{{AWS_AUTH}}` (`aws_auth` transforms). The rendered file is written with private permissions.

### Host allowlist

The allowlist is the hosts of every rendered grant, so granting a new host opens it. Ended grants' hosts stay reachable too, so their placeholder reaches `deny_tokens` and fails loudly instead of failing at CONNECT. The public package registries (pip/uv, npm/pnpm/bun/yarn, cargo's sparse index and downloads, Go modules and checksums) are always reachable so installs under `vp run` just work, and so are the hosts in `allowed.tsv` (`vp allow`, for a registry's CDN or a git host). Those carry no credential: they are reachable, and no placeholder is ever swapped there; a private registry's token is a grant like any other. `vp allow` takes exact hosts without a port (it is reachable on any port).

### `deny_tokens`

Every rendered placeholder has a `deny_tokens` entry:

- An active grant is bound to its machine's IPs (`allow_from`) and, when the machine has a token, to that token in the tunnel's Proxy-Authorization (`allow_client`, `allow_client_sha256`; iron-proxy patch 0006). Use from anywhere else is refused as `wrong_machine`. An unknown machine, or one whose token was revoked, gets no `allow_from`, so the placeholder is rejected everywhere (fail closed). A machine still enrolling has no token hash yet; it is rendered as `pending`, which nothing matches.
- The proxy enforces expiry itself (`expires_at`, `expired_message`; iron-proxy patch 0009), so a grant ends on time even when `vp serve` is down and nothing reloads.
- An ended grant is refused as `revoked` or `expired`, with the time and a grant link or "Ask the owner".

### `secrets` entries and `aws_auth`

Each active proxied grant renders one `secrets` entry with `require_approval: true`: the proxy swaps only placeholders that `deny_tokens` approved for the request (its machine's address and token), however the request encodes them (iron-proxy patch 0010). Each entry carries an `outside_rules` message (iron-proxy patch 0007) for requests the grant's rules don't cover. Each entry also sets `swap_back` (iron-proxy patch 0014), so the real value never comes back to the machine in the response either: an upstream that echoes it is answered with the machine's placeholder in its place. Each entry is preceded by a YAML comment naming the grant, machine, secret and expiry, for people reading the rendered file.

The header is rendered in Go's canonical form (`x-api-key` -> `X-Api-Key`). iron-proxy moves a swapped header to the configured name; a non-canonical name hides it from every later entry, so a second machine's grant for the same header used to go out unswapped.

One grant that can't render (for example a source this `vp` no longer supports, or an unknown secret) must not keep the others, or a revocation, from rendering: it is skipped with a message, and its placeholder stays bound in `deny_tokens` and is swapped nowhere.

### YAML quoting

All values are written as double-quoted YAML scalars. YAML's double-quoted escapes are JSON's, so JSON string escaping keeps control characters from breaking the line. YAML also refuses DEL, the C1 controls except NEL, and U+FFFE/U+FFFF anywhere in a file, so those are escaped too: one of them once made iron-proxy reject every later config, and revocations stopped taking effect.

### Reload and the fallback config

A config the proxy refuses must never keep a revocation from taking effect. When iron-proxy rejects a reload, `vp` writes and loads a fallback config that swaps nothing and refuses every placeholder: revoked and expired ones as such, active ones as `paused` ("the broker's proxy refused its config…"). The change and every revocation are then live, as refusals, until the owner fixes the cause and `vp apply` (or `vp serve`) loads the full config again. If even the fallback is refused, or the reload can't reach the proxy, the change is saved but NOT live. Every failed reload, paused fallback included, leaves `reload.pending` in the state directory and every successful one removes it; `vp serve` reloads on each tick while it exists, so a saved change that alters no grant or machine (an `allow` or `secret` change, a store switch) and a paused fallback after a `vp serve` restart converge once the cause is fixed. The process remembers when a reload last succeeded and the last error.

## Serving

`vp serve [--interval SECS] [--listen ADDR] [--ui ADDR]` polls the stores and reloads the proxy whenever the rendered config would change: on expiry, when an ended grant passes the retention period, when a machine's addresses or credential change, or after a CLI change whose own reload failed. It also keeps OAuth connections fresh and reloads after each new access token. The loop itself never writes `grants.tsv`; only the owner page (`--ui`) does, when the owner grants or revokes.

`--listen` answers `vp run`, `vp list` and `GET /v1/catalog` (names only) from registered machines; the owner page shows the machine install command for the `--listen` address. `--ui` serves the owner's web page (loopback or tailnet address only). `--catalog` is accepted and ignored with a warning: the catalog moved onto `--listen`, and services installed before that still pass it.

## The owner page API

The owner page (`ui.rs`) calls the same functions as the CLI: adding a secret, granting (flag checks, store, `issued` audit row), revoking grants, and revoking a machine.

### Grant links

When `VP_UI_URL` is set, `vp run`, the catalog and revoked or expired denials print a grant link, `$VP_UI_URL/grant?machine=…&secret=…`, that opens the grant sheet, like the URL `tailscale up` prints. It carries only the machine and the secret (the secret is omitted when empty): the owner picks the host, rules and mode, so an agent can't hand over a link to a broad or real-value grant.

## Asks (src/ask.rs)

A request the broker refuses as `not_granted` or `credential_outside_rules` becomes a pending ask, so the owner hears about it without the agent reaching them out of band. Asks need the owner page: they are recorded only when `VP_UI_URL` is set, and outside-rules asks only while `vp serve --ui` runs.

**Recording.** `not_granted` is recorded by `/v1/env` (src/endpoint.rs) for each wanted variable with no grant, at the moment it would print a grant link. `credential_outside_rules` happens in the proxy, so the log follower (`audit::follow`, which `--ui` starts) records it from the refusal line, attributed to the machine the proxy's verified client annotation names, and only when that machine holds the refused grant. Lines logged before `vp serve` started are never turned into asks, so a restart replays nothing. An ask in `asks.tsv` holds the machine, the kind, the grant it came from, the secret, the variable, the host, the method and the path, with control characters replaced and each field cut to 256 characters. It never holds a placeholder or value: the path is the proxy's (which already writes `[redacted]` for a placeholder) with any placeholder masked again and the query dropped.

**Caps.** Per machine: an identical ask (same kind, secret, variable, host, method and path) that is pending, or declined in the last hour, only counts up; at most 5 asks pending at once (`OPEN_MAX`) and 10 new ones an hour (`HOURLY_MAX`). Past a cap nothing is recorded or sent, and `vp run` says the owner was not asked again. Asks expire after a day unanswered and are dropped from `asks.tsv` a week after they ended; `vp machine rm` drops the machine's asks.

**Notifying.** One channel, needing no new service on the broker: a URL the owner sets with `vp ask notify URL` (kept in `$VP_STATE/ask-webhook`, mode 0600), posted once per new ask with `curl`, ntfy-shaped: a plain-text body naming the machine, secret, variable and host and linking `$VP_UI_URL/ask?id=…`, and `Title`, `Click` and `Tags` headers that ntfy reads and other webhooks ignore. The body never holds a placeholder, value or path. The URL goes to curl on stdin (`-K -`), since an ntfy or Slack URL is itself a credential, and only `https://` is accepted, or `http://` to loopback, never with a user part (`http://localhost:1@example.com` names example.com). Without a URL, asks still show on the owner page and in `vp list`. `vp ask notify --slack URL`, or any URL on `hooks.slack.com`, sends to a Slack incoming webhook instead: one JSON `{"text": …}` message per ask, naming the machine, secret, variable, host, method and path and linking the approve page as `<URL|Approve or decline>`. Everything the machine controls in it (machine name, secret, variable, host, method, path) goes in a code span with backticks turned into `'` and `&`, `<`, `>` escaped, so a refused request can't inject a link, a mention such as `<!channel>`, or formatting such as `*bold*`; only the approve link is a real link. Every ask field also turns invisible characters (Cc, Cf, Zl, Zp: line and paragraph separators, bidi overrides, zero-width marks) into `?`, on every channel. A `hooks.slack.com` host is recognised in any case, with `:443` or a trailing dot; look-alike or percent-encoded hosts stay ntfy. The file then holds `slack URL`; since a Slack webhook URL is a credential, `vp ask notify` only says that a Slack webhook is set, and neither it nor a refused URL's error message repeats the URL. Plain `vp ask notify URL` keeps the ntfy shape.

**Answering.** The owner page's `/ask?id=` (`#/ask/ID` once loaded) shows one ask and proposes the narrowest rule that covers it: exactly the refused method (an unusual one such as `FOO` is offered as it is) and path. A path segment the proxy redacted is proposed as `?*` (one segment); a path holding a glob character (`*`, `?`, `[`, `]`, `\\`, `,`, `;`) is not proposed at all, so the owner types it. The proposal draws only on this machine's own active grant for the variable, never on another machine's grant or an ended one. The owner can change host, method and path, and picks a TTL (default 1 hour; 15 minutes to a day on the page). `POST /api/ask` takes `id`, `action` (`approve` or `decline`), `host`, `method`, `path`, `ttl` and, for an ask without a secret, `secret`; any other field (`mode`, `placeholder`, `var`, `machine`, `keep`) is refused, and an approval must name a method or a path. An approval never shortens or removes what the machine already has, and it is made in a way a failure can be finished: before the grant is written, `asks.tsv` records the intent in the still pending ask (`result` holds the grant ID it will create, or `GRANT@END` for a rule it will add), and a failed save of that record means nothing was granted. After the grant is written the ask is marked approved; if that save fails the grant is applied to the proxy anyway, the owner page says so (500), and approving again finds the intent, sees the grant or the rule already there and only marks the ask approved. The machine sees `grant` on an ask only once it is approved.

- When the machine has an active grant for the variable, the approval adds one rule to that grant, with its own expiry (the TTL, never past the grant's own). The grant keeps its ID, placeholder, earlier rules and expiry, so running programs need no restart, and when the rule ends the grant is exactly what it was. The rule is rendered with `expires_at` (iron-proxy patch 0019), so the proxy stops honouring it on time even when `vp serve` is down; `vp` drops it when it reads the store after that. In `grants.tsv` added rules are columns 16 to 18 (their expiries, comma-separated, then methods and paths encoded like columns 7 and 8), and column 15 is written, empty or `unsafe-name`, whenever they are present. The audit gets a `widened` row with the added rule and its end. If that grant is passthrough, or for another secret or host than the approval names, the approval is refused (409): it would replace the grant, which the owner does with `vp grant`.
- Otherwise the approval holds the store lock and calls `grant_with`, the function `vp grant` calls, with that one rule, so it gets the same checks and the `issued` audit row. It is always a proxied grant with an expiry: an ask can't produce a passthrough or never-ending grant.

AWS (SigV4) asks are answered on the CLI. A decline is recorded with its time, except while the ask is half approved (its `result` names a grant or rule that is live): then the decline answers 409, so a declined ask never sits beside live authority, and approving again finishes it; once the owner revokes the half-made grant the ask can be declined. A half-approved ask that nobody answers still expires after a day while the grant it made runs to its own TTL, which the owner was told by the 500. An answered ask can't be answered again, and an expired one answers 410. An ask whose machine is gone or whose token is revoked can't be answered (409), and `vp revoke --machine` forgets the machine's asks, so a machine that re-enrolls gets nothing it asked for before.

**What the agent sees.** `vp run` (which sends `ask=1` to `/v1/env`) prints, per missing variable, that the owner was asked (with the ask's ID), to retry after 60 seconds and then every few minutes, and that `vp list --json` shows the answer under `asks`; or that the owner declined; or that the cap was reached. The outside-rules denial says the same when the broker has an owner page. Both views of `vp list` include `asks`: the machine's own (with `retry_after` while pending) or every machine's, with the proposal, in the owner's.

## Misc

- `--ttl` and `--older-than` take `30s`, `15m`, `4h` or `2d`. The unit is the last character, not byte, so input like `1é` is refused rather than crashing.
- Times print as `YYYY-MM-DD HH:MM:SS UTC` (Howard Hinnant's civil-from-days algorithm).

## Secret stores (src/store.rs)

Secret stores hold the real values; VP only names them. A row in `secrets.tsv` is `NAME<TAB>SCHEME:REFERENCE`. `vp secret add` refuses `file:` and `env:` sources, so a key's value never lives on the broker; the proxy still reads the ones an older broker has until `vp store switch` moves them. Every scheme is a `Store`, for example `op:op://vault/item/field` for 1Password. Grants, placeholders, machines and their tokens name a secret only by NAME. Because of that, pointing a secret at another store (`vp store switch`) keeps all of them.

One broker can hold secrets from several stores at once: each row's scheme picks its store. One store is *active*. Its scheme is in `$VP_STATE/store` (default `op`). `vp connect` writes new OAuth tokens to the active store, and `vp store switch` makes its target the active store.

VP never asks a store for a value except for passthrough grants and the OAuth tokens it owns there. Errors from `check` name items, never values. `list` returns every reference a secret can name, sorted, with a readable name (`container › item › field`). It never returns values and skips items VP owns. `read` returns one value without a trailing newline. `source_yaml` returns the iron-proxy `source:` block for a reference; lines after the first are indented by the given indent. The default `check_reference` rejects only an empty reference. Stores override it to reject any reference they could never resolve, and the error says what a valid reference looks like.

The owned-item methods are `create_owned`, `update_owned`, `delete_owned`, `describe_owned` and `owned_ref`:

- `create_owned` makes an item for one OAuth connection. Its fields are `credential`, then `refresh_token` when there is one. The item is marked so that `list` skips it. `container` is `vp connect --vault`, or None for the store's default. The returned handle is what the other owned-item methods take.
- `update_owned` gets `previous`, the refresh token the write replaces (None when unknown). A store with check-and-set (Vault's `cas`, and the fake stores) refuses the write when the item no longer holds that token, because another broker renewed in between. oauth.rs compares before it writes, so a store without check-and-set may ignore `previous`.
- `describe_owned` is the human description, such as `1Password item vault/ID`.
- `owned_ref` is the reference to one field of an owned item, in the form `read` and `source_yaml` take.

A store without write access keeps the default methods, which refuse.

`elsewhere` and `list_place` are for stores whose setting picks one container of several that a reference can name (1Password's vault). `elsewhere` returns the container a reference names when it isn't the configured one, and `list_place` lists that container. Other stores return None from `elsewhere`, so `settled` (same store, not elsewhere) is the same as same scheme for them.

`split_field` and `join_field` are for stores whose `list` names items rather than fields (Vault lists paths). `split_field` splits a reference into the listed item and its field. `join_field` does the reverse for `vp store switch`. Stores that list fields return None from both.

`all()` lists every known store, configured or not. 1Password is first because it is the default. `of_source` returns None for `file:`, `env:` and unknown schemes. The `fake-store` cargo feature, which only the test bed builds, adds the stand-in stores `fakea` and `fakeb` and the fixture store `fixture` (`fixture:ITEM/FIELD` is the file `$VP_STATE/ITEM/FIELD`). `vp store switch` leaves fixture secrets where they are (`switchable`). A release build has none of them, so it can't keep a key's value either. `names(src, store, reference)` is true when a secret source names a listed reference or one field of it. `shown` displays a reference the way people and agents see it. `op://vault/item/field` already names its store, so it is shown as is. Other references are shown with their scheme, as `secrets.tsv` stores them (`vault:kv/app#key`).

`cached_list` calls `store.list()` at most once a minute per store. It is used by the catalog, `vp list` and the owner page. The limit exists because of rate limits: a 1Password service account gets 1,000 reads an hour. The cache entry is also dropped when the store's configured label changes.

### `vp store switch`

`vp store switch TO [--vault VAULT] [--map NAME=REF]... [--dry-run]` moves the broker to store TO while `vp serve` runs. The caller holds the state lock, so no renewal runs during the switch. Each secret in another store is repointed at the field in TO with the same readable name after the container. Use `--map NAME=REF` for the rest. Each OAuth connection's tokens are copied into a new item in TO, and then the proxy reloads with the new sources. Names, grants, rules, expiries, placeholders, machines and their tokens are not touched, so agents keep running with what they already hold. The old OAuth items are deleted only after the proxy has loaded the new ones. Their handles go to `$VP_STATE/oauth-old.tsv` before `oauth.tsv` is saved, and `collect_old` deletes each one that no connection names, after every successful reload and so on a later `vp store switch` too: a reload that failed, a `vp` killed after the cutover, or a store that refused the delete all leave the file for the next run. A row that a connection names is dropped unread, and a row whose item is already gone (a delete that fails while the item can't be read and the store answers) is dropped silently. If a copy fails part way, the copies already made are deleted and nothing else changes; a `vp` killed between a copy and `oauth.tsv` leaves that copy, which only the target store's own listing shows.

Matching uses the readable name of the reference in its current store, without the container. If the source store lists items rather than fields, the field is appended to the item's name. If the target lists items only, the switch finds the target item with the same name as the key's item. The listing can't show fields, so the switch reads the field to confirm it exists. The OAuth connections' secrets are repointed by `oauth::move_to`, and the switch keeps those rows from the fresh `secrets.tsv` rather than overwriting them. If any secret has no match, nothing changes.

Switching to the store a secret is already in also moves it when the reference names another container: `vp store switch op` moves every secret and OAuth item outside `VP_OP_VAULT` into it, matching names in the listing of the vault they are in now. `--vault NAME` picks a new vault for this run (`op::move_to_vault`); a switch that gets that far saves it as `VP_OP_VAULT` in `$VP_STATE/setup/stores.env` before the reload, so a run again after a failed reload finds the new vault. A vault the installer set in `/etc/vp/broker.env` is refused: the environment wins over that file, so the install line changes it, and a plain `vp store switch op` then moves everything into it. The owner page's Broker tab runs the same switch (`POST /api/store/switch`, which runs `vp store switch` with `--dry-run` for its preview). Bitwarden's project, Vault's mount and AWS's region have no such move yet. Vault references name their mount, so `vault.rs` could implement `elsewhere`; Bitwarden references are secret IDs and AWS ones are names in the configured region, so neither says which project or region it is in.

### How to add a store

1. Add `src/store/<scheme>.rs` with a unit struct that implements `Store`, and add one line for it in `all()`. Keep everything about the store in that file.
2. `configured` reads the store's settings from the environment (`VP_<SCHEME>_*`). It returns None when they are missing, so an unconfigured store is invisible.
3. `list` returns `(reference, readable name)` pairs, never values. Name each one `container › item › field` (1Password: `vault › item › section › field`). `vp store switch` matches secrets across stores by everything after the container, so an item migrated with the same item and field names maps itself. Skip the items VP owns (its OAuth tokens).
4. `source_yaml` is the iron-proxy `source:` block for a reference. iron-proxy reads the value itself; VP must not fetch it into a file on the broker.
5. `read` returns one value, and is used only for passthrough grants and OAuth renewals.
6. The owned-item methods let `vp connect` keep OAuth tokens in the store. A store without write access keeps the defaults, which refuse.
7. Prove it end to end in `tests/smoke.sh`. Test against the real CLI or server, or a stand-in like `tests/fakes/fake-op`, and include a real swap through iron-proxy. Also run the smoke test's "store switch" section between your store and 1Password: copy the fake vault's items into your store, then `vp store switch` there and back while `vp serve` runs. `fake.rs` is a complete, small store to copy from.

### 1Password (src/store/op.rs)

1Password is the default store: `op:op://vault/item/field`. It is connected when `VP_OP_VAULT` names the service account's vault. `op` (or the binary in `VP_OP`) reads `OP_SERVICE_ACCOUNT_TOKEN` itself, and so does iron-proxy's `1password` source. `op item get` returns values in its JSON, so values pass through VP's memory, but VP keeps, prints and serves only references. A listing makes one `op item get -` call for every item by passing the `op item list` output on stdin. Fields without a value are skipped. `website` reads one item with `op item get ITEM --vault VAULT`, and `item` cuts a field reference to its item, `op://VAULT/ITEM`. The real `op` omits `value` on empty fields, and items made with `op item create` store an unset DATE field as `"0"`. The reference is what a secret stores. `op` uses an ID for an item or field when its title doesn't fit in a reference, so the readable name is shown next to the reference and never parsed back.

VP's OAuth items are API credentials titled `vp-oauth-<name>` and tagged `vp-oauth` (`OP_TAG`). They go in `VP_OP_VAULT` or the vault given by `vp connect --vault`. Their handle is `op://VAULT/ITEM_ID`. Listings skip tagged items. The access token is offered as the connection's own secret, and the refresh token must never be granted. A vault name containing `/` is refused because it would break the `op://VAULT/ITEM_ID` handle. Item JSON, including the tokens, goes to `op item create` and `op item edit` on stdin. On failure, VP quotes only the first two arguments and `op`'s stderr; `op` errors name items and vaults, never values. op.rs has its own minimal JSON parser for `op` output. It accepts a stream of whitespace-separated values, because `op` prints one object per item. Numbers, booleans and null all parse as `Other`.

### Bitwarden Secrets Manager (src/store/bws.rs)

References are `bws:<secret id>`. The broker's identity is a machine account access token in `BWS_ACCESS_TOKEN`. It is read by the `bws` CLI (or the binary in `VP_BWS`) and by iron-proxy's `bitwarden` source. That source comes from our patch 0008: it runs `bws secret get <id>`, and `BWS_CLI` names its binary. Bitwarden is connected when `VP_BWS_PROJECT` holds the ID of the project VP lists and writes. `BWS_SERVER_URL` points both VP and iron-proxy at a self-hosted or EU server. Every Bitwarden secret and project is named by a UUID. A reference must be a UUID, optionally followed by `/key` (an owned item's field, `[A-Za-z0-9_]+`). The readable name is `project › key`. `bws secret list` returns values along with the keys, so values pass through VP's memory, but VP keeps, prints and serves only IDs and names.

VP's OAuth items are one secret per connection. Each is keyed `vp-oauth-<name>`, has a note that starts with `vp-oauth`, and holds a JSON value (`{"credential":…,"refresh_token":…}`) so that a renewal replaces both tokens in one write. Their handle is the secret's ID. A grant's source is `bws:<id>/credential`, which iron-proxy reads with `json_key`. Listings skip any secret whose key or note starts with `vp-oauth`, so the refresh token is never offered. Bitwarden has no check-and-set, so a renewal relies on oauth.rs comparing tokens first. `bws` takes values only as command-line arguments. While a write runs (milliseconds, once per renewal), the tokens are visible in that process's command line to other users of the broker who can list processes. 1Password writes go over stdin instead. For the same reason, a failed `bws` call quotes only its first two arguments (the subcommand). The stderr is quoted with whitespace collapsed and cut to 300 characters; `bws` errors name secrets and projects by ID, never values.

### HashiCorp Vault / OpenBao (src/store/vault.rs)

Vault references point into a KV version 2 engine: `vault:MOUNT/PATH#FIELD`. The proxy reads a value through iron-proxy's `vault_kv` source (`json_key: FIELD`). Values go from Vault straight to the proxy and never through VP, except for passthrough grants and VP's own OAuth items. Without `#FIELD` the proxy gets the whole secret as a JSON object. AWS key pairs need this (`AccessKeyId`, `SecretAccessKey`, read with `json_key` by `vp grant --provider aws`). `read` requires a field.

Vault is connected when `VP_VAULT_MOUNT` names the KV mount VP lists. VP and iron-proxy both reach Vault through the standard `VAULT_ADDR`, `VAULT_TOKEN`, `VAULT_NAMESPACE` and `VAULT_CACERT`. Mounts may contain `/`, so a reference that starts with `VP_VAULT_MOUNT/` uses that mount; otherwise the mount is the first segment. Some references are refused: paths with a leading or trailing `/`, `//`, `.` or `..` segments, tabs or line breaks, `?` or `%`, and fields containing `#`. These could escape the path or change the request URL. Paths are percent-encoded for the URL, except for unreserved characters and `/`.

The listing names paths only. It walks the mount's `metadata/` with LIST and never reads a secret, so VP holds no values while listing, and the catalog needs only `list` on `MOUNT/metadata/*`. Field names are not listed because KV metadata doesn't carry them; the owner names the field when adding the secret (`vault:secret/openai#api_key`). Readable names are `mount › folder › … › secret`. A listing walks at most 5,000 paths (`MAX_PATHS`), so a huge mount can't stall the catalog.

VP's OAuth items are `MOUNT/vp-oauth/<name>-<random>` (`vp connect --store vault`; `--vault` picks another mount). They are marked in `custom_metadata`. Listings skip the `vp-oauth/` folder, so a refresh token is never offered. Every sign-in gets a new path, and the connection it replaces is deleted afterwards by its own path. New items are written with `cas: 0` (only if absent). A renewal reads the item, checks that it still holds the refresh token being replaced, and writes with check-and-set against the version it read. Vault then refuses the write if anyone wrote since that read, so a broker never overwrites a newer pair another broker wrote in between. The version is a number, which the shared JSON parser doesn't keep, so VP reads it from the raw body's `metadata` object. Vault writes `metadata` after `data`, whose keys could be named anything, so VP takes the last `"metadata":`. Read and HTTP errors name the path, never a value.

HTTP goes through `curl` because std has no TLS. The token and every body go to curl's stdin as a config file (`curl -K -`), never as arguments, so they don't show up in `ps`. Inside the config file's quoted strings, `\`, `"` and line breaks are escaped. Each request has a 15-second `max-time`.

### AWS Secrets Manager (src/store/aws.rs)

AWS references are `aws:SECRET_ID` for a whole secret, or `aws:SECRET_ID#KEY` for one top-level string of a key/value (JSON) secret, as the console creates them. SECRET_ID is the secret's name or ARN; names can't contain `#`. For `source_yaml`, an ARN supplies its own region, and a bare name uses the broker's region.

AWS is connected when `VP_AWS_SM_REGION` names the region. VP talks to AWS with the `aws` CLI (`VP_AWS`, default `aws`), and iron-proxy reads it with its `aws_sm` source. Both find credentials the same way (environment, profile, SSO, instance role), and VP stays std-only with no signing code of its own. The broker's identity needs `secretsmanager:ListSecrets`, `BatchGetSecretValue` and `GetSecretValue` on the secrets it may list. For OAuth it also needs `CreateSecret`, `PutSecretValue`, `DeleteSecret` and `TagResource` on `vp-oauth-*`.

To find a key/value secret's keys, `list` reads each secret's value with `batch-get-secret-value` (at most 20 secrets per call). Values therefore pass through VP's memory, but only names are kept, printed or served. Binary secrets and JSON objects with no string value are skipped: iron-proxy can't swap them in, and such an object is configuration rather than one credential.

VP's OAuth items are secrets named `vp-oauth-<name>-<hex>`, tagged `vp-oauth=<name>`, holding `{"credential": …, "refresh_token": …}`. Their handle is the name, and grants read `aws:<name>#credential`. Listings skip anything with the `vp-oauth` tag. Tokens reach the CLI on stdin (`--secret-string file:///dev/stdin`), never in its arguments. AWS has no check-and-set, so a renewal relies on oauth.rs comparing first. Deletion uses `--force-delete-without-recovery` so that a deleted connection's tokens don't linger through a recovery window. On failure, VP quotes only the operation name and the CLI's stderr; the CLI's errors name secrets and operations, never values.

### Fake stores for tests (src/store/fake.rs)

`fakea:` and `fakeb:` are two stand-in stores, so `smoke.sh` can switch stores while the broker runs and check real swaps through iron-proxy. Each one is a directory (`VP_FAKE_STORE_A`, `VP_FAKE_STORE_B`; unset means not connected) with one file per field: `DIR/ITEM/FIELD`. A reference is `ITEM/FIELD` (no `..`), and its readable name is `DIRNAME › ITEM › FIELD`. iron-proxy reads the file itself (`type: file`), so the values sit on disk. These stores are for tests only, never for a real broker. A number N in `DIR/.fail-writes` makes the store refuse the next N writes, to simulate an outage. Owned items are `vp-oauth-<conn>-<hex>` directories, which listings skip as 1Password does. A write replaces the whole item directory so that a field the new pair lacks doesn't survive. `update_owned` does check-and-set the way Vault's `cas` does.

## OAuth (src/oauth.rs, src/oauth/)

`vp connect` creates OAuth connections whose tokens VP keeps fresh in a secret store.

GitHub uses the device flow. `vp connect github <name> --client-id ID` prints a code to enter at github.com/login/device from any browser, such as a phone, so the broker needs no callback URL and no client secret. GitHub App user tokens expire after 8 hours and come with a single-use refresh token: every refresh returns a new one and invalidates the old one. That is why VP owns the refresh, not iron-proxy. If no client ID is passed, VP uses `VP_GITHUB_CLIENT_ID`, then the app created on this broker with `--create-app` (`github-app.tsv`), then the shared GitHub App whose client ID VP ships (`SHARED_GITHUB_CLIENT_ID` in `oauth.rs`, owned by the maintainer). VP checks that the target store is connected before the sign-in, so the owner doesn't enter a code for nothing. The sign-in can simply be repeated, so if saving to the store fails, nothing is kept.

Both tokens live in one item that VP writes to a secret store (see `store.rs`): the active store, or the one given with `--store`. In 1Password the item is `vp-oauth-<name>` in the service account's vault (`--vault`, default `VP_OP_VAULT`), tagged `vp-oauth` so the catalog never offers its fields. The connection is the secret `<name>`, whose source is the item's `credential` field (`op:op://VAULT/ITEM_ID/credential`). Grants, placeholders, machine binding and revocation therefore work as for any store secret. The refresh token is stored next to it and is never granted. `oauth.tsv` keeps only the item handle (`op://VAULT/ITEM_ID` as is, for rows from before stores were pluggable, or `SCHEME:ITEM` for other stores), the expiry times (unix seconds; 0 means never) and the GitHub login read from `GET /user` at sign-in. No token is on the broker's disk except a renewal's pending pair, below. Signing in again creates a new item and deletes the one it replaces.

### Renewal rules

- A token is due for refresh when less than a quarter of its lifetime is left, with that margin capped at 10 minutes (`REFRESH_MARGIN_CAP_SECS`). Tokens that never expire (no refresh token, or a sign-in reply without `expires_in`) are never renewed. A refresh reply without `expires_in` keeps the connection's previous lifetime, so a connection that was renewing keeps renewing.
- `vp serve` calls `refresh_due` every tick. It moves pre-1Password connections into the active store, retries pending store writes, and renews connections that are due. A connection that failed is retried at most once a minute (`FAILED_RETRY_AFTER_SECS`). The last error per connection appears on the owner page until a success clears it.
- The state lock is held from reading the refresh token until its successor is saved, so a backup and `vp connect refresh` see one state. `oauth.tsv` is saved after every attempt: once GitHub answers, the old refresh token is dead.
- A renewal reads the refresh token from the store and exchanges it at GitHub. It then writes the new pair to the item, trying three times with waits of 0, 2 and 5 seconds (`STORE_WRITE_RETRY_WAITS_SECS`). Only after that does it reload the proxy, whose store source caches a value until the next reload. A `vp serve` that starts with any OAuth connection reloads the proxy at its first tick, because it cannot know whether the previous one died between a renewal's store write and its reload; the proxy would otherwise keep serving the old access token until the next renewal. A reload that fails is retried every tick.
- The refresh token the provider just replaced is dead, so the pair it issued is the only live one until the store holds it. VP saves the pair to `$VP_STATE/oauth-pending/<name>` before the first store write, so a `vp` killed at any point after the provider answered still finds it (a kill before that is outside what VP can recover: the provider may have rotated the token without VP ever receiving the reply), and deletes it once a store write succeeds. The file holds `access<TAB>refresh<TAB>the refresh token it replaced`; it is on the broker's disk (mode 0600, written atomically) from the provider's answer until a store write succeeds, which is only a moment unless the store refuses the write three times. Then `vp serve` writes that file to the store once a minute until the write succeeds, then deletes the file. A pending pair is written only over the token it replaced. If the store holds a different refresh token, another broker renewed after this one did, so the pending pair is already dead and is dropped. After a successful write the file must be removed; left behind, it would be dropped the next time anyway. `clear_pending` removes the directory only when it is empty, because backups hold files, not directories. A `vp connect refresh` whose tokens are still waiting in `oauth-pending` changed nothing the proxy reads, so the proxy is not reloaded.
- `vp store switch` refuses to move a connection while its renewal waits on disk; the pending write must settle first so the move copies the live pair. `move_to` copies each connection's tokens into a new item in the target store and points its secret there. The caller holds the lock, so no renewal runs in between. The old items are noted in `oauth-old.tsv`, and the caller deletes them after the proxy reloads.
- Connections from before 1Password keep the refresh token in `oauth.tsv` and the access token in `$VP_STATE/vault/<name>`. `vp serve` or the next `vp connect refresh` moves them into the active store once that store is connected.

### Tokens are never exposed

Outbound HTTPS goes through `curl` because std has no TLS. Stores are reached through their CLIs (1Password: `op`, `VP_OP`). Tokens go over stdin, never in arguments, so they don't show up in `ps`. A token request's form body and its `Authorization: Basic` header go in a curl config on stdin (`-K -`), and the `Authorization: Bearer` header for `GET /user` goes on stdin (`-H @-`). Token responses containing tabs or line breaks are refused because they would corrupt `oauth.tsv` and the pending file. GitHub requests time out after 30 seconds (15 seconds for `GET /user`). The user API is `VP_GITHUB_API_URL`, else api.github.com for github.com, else `BASE/api/v3` for GitHub Enterprise. `VP_GITHUB_URL` overrides `https://github.com`, for a mock in tests. It is stored per connection, so `vp serve` refreshes against the same server.

### `vp connect oauth2`: any provider, with the owner's own app

`vp connect oauth2 <name> --client-id ID` signs in with authorization code and PKCE (S256) against an OAuth app the owner registered at the provider. VP ships no client ID for it. `--preset` fills in provider facts only: endpoints, how the client secret is sent, how scopes are joined and named, extra authorization parameters, and the hosts the grant hint names (`PRESETS`). Without a preset, `--auth-url` and `--token-url` name the endpoints; both must be HTTPS, or plain HTTP on loopback for tests.

- **State and verifier.** Each sign-in gets a random 128-bit `state` and a 256-bit verifier. The verifier exists only in the `vp connect` process's memory and goes only to the token endpoint, so a code caught anywhere else can't be redeemed. A callback whose `state` differs is refused and VP keeps waiting, so a local process or another tab can't complete the flow with a code of its own.
- **Callbacks.** `--callback loopback` (the default) redirects to `--redirect-uri`, `http://127.0.0.1:8790/callback` unless given, which the owner registers at the provider. VP listens there, which is enough on `vp try` or a laptop broker. On a remote broker the browser ends on a page that doesn't load; the owner pastes its address into `vp connect`'s stdin or on the owner page (`POST /api/oauth/paste`). `--callback broker` redirects to `VP_UI_URL/oauth/<name>/callback` on the owner page, which only the owner's browser has to reach. It is the default when the preset allows it and `VP_UI_URL` is HTTPS. That route takes no owner token, because the browser comes from the provider's redirect; the `state` is the check. Registered machines still get 403 there, as on every owner-page route. Both routes hand only the callback's query to `vp connect` through `$VP_STATE/oauth-flows/<name>.query` (mode 0600); `oauth-flows/<name>` holds the expected `state` while the sign-in waits, and both files go when `vp connect` ends. Codes never reach `vp serve`'s log.
- **Only the connection's own secret reaches its item.** `vp secret add` and `vp grant` refuse any other secret whose reference names a connection's store item (by handle, ARN, partial ARN, 1Password item ID, or anything containing `vp-oauth`), so the refresh token and client secret can't be granted under another name, and a `--resource` connection's credential can't be granted to another host through a second secret. `vp secret add`, `vp secret paste` and `vp secret rm` refuse a connection's own name and point to `vp connect rm`: replacing or removing its row would leave the connection renewing a credential no secret reads, or pasting would overwrite its token file on the broker's disk. Connection names are letters, digits, `.`, `_` and `-`, checked before anything is written. Two `vp connect oauth2` runs of one name can't both wait: the flow file is created exclusively.
- **Client secret.** Optional. Bitwarden is refused for connections with a client secret, since `bws` takes values only as arguments and every renewal would show it in the process list: at `--client-secret-stdin`, when RFC 7591 registration returns a secret, and in `vp store switch bws`. `--client-secret-stdin` reads it from the first stdin line, never from arguments. It is kept in the connection's store item as `client_secret`, next to `credential` and `refresh_token`, and sent with every exchange and refresh: `--client-auth post` (in the form body, the default) or `basic` (HTTP Basic, the client ID and secret form-encoded first, as RFC 6749 says). Without a secret, the client ID goes in the body (a public client). The secret is never granted: only `credential` is a secret source, and listings skip VP's items.
- **Token replies.** JSON or form-encoded. A reply with an `error` field is an error, whatever its HTTP status, which covers Slack's `200` with `"ok": false`; VP shows `error` and `error_description`, control characters replaced and cut to 300 characters. When the top level has no `access_token`, the tokens are read from `authed_user` (Slack user tokens). A refresh reply without `refresh_token` keeps the stored one and its expiry (Google), instead of treating the connection as never expiring.
- **Health.** Each connection records when its current refresh token was issued (`oauth.tsv`'s last column). When `vp serve`'s renewal is refused, the owner page shows the provider's error code and how old the refresh token was. Only `invalid_grant` and its provider spellings (`bad_refresh_token`, `invalid_refresh_token`, `refresh_token_already_used`) mark a connection dead (`dead` in `/api/state`) and say to sign in again; the Google preset adds that apps in Testing mode get 7-day refresh tokens. `invalid_client` and `unauthorized_client` name the app's client ID or secret instead, and an HTTP 429 or 5xx without an `error` is called temporary. A failed renewal never touches the stored access token, so the proxy keeps serving it until it expires.
- **Presets.** `linear` (comma-joined scopes, broker callback allowed), `slack` (user tokens: `user_scope`, comma-joined, redirect `http://localhost:8790/callback`, since Slack counts only `localhost` redirects as desktop ones; `vp connect oauth2 --manifest slack` prints the app manifest) and `google` (Desktop client, loopback only, `access_type=offline` and `prompt=consent` so every sign-in returns a refresh token). Microsoft 365 has its tenant in the URL, so its recipe passes `--auth-url` and `--token-url`. For a `localhost` redirect the listener binds both 127.0.0.1 and ::1, since browsers may try either. `vp connect oauth2` prints the exact redirect URI the app must have registered. Recipes are in [OAuth and API-token services](../../docs/oauth.md).
- **Discovery and registration.** `--issuer URL` reads `/.well-known/oauth-authorization-server`, then `openid-configuration` (each with the issuer's path appended, as RFC 8414 says) and fills in any endpoint not given. The metadata must name the same issuer, or VP refuses it. With no `--client-id` and a `registration_endpoint`, VP registers itself as a public client for its redirect URI (RFC 7591, `token_endpoint_auth_method: none`); a client secret the server returns anyway is kept like any other. This is for remote MCP servers and others that offer it.
- **Device flow.** `--device`, or an issuer with a device endpoint and no authorization endpoint, signs in with a code entered on any device (RFC 8628), polling as the server asks (`slow_down` adds 5 seconds). It needs `--client-id`.
- **Resource (RFC 8707).** `--resource URL` is sent on the authorization, the exchange and every refresh, and kept in `oauth.tsv`. A grant of that connection must name the resource's host: VP refuses any other host, and passthrough.
- **Forwarding receiver (#60, `src/oauth/receive.rs`).** `vp connect oauth2 --receive OWNER_PAGE_URL` runs on the owner's machine. It listens on the loopback redirect (default `localhost:8790`, both 127.0.0.1 and ::1, path `/callback`) and posts only the callback's query to the owner page's `/api/oauth/paste`, with the owner token from `VP_UI_TOKEN` or one stdin line, or with `--tailnet` through the owner's Tailscale login and a same-origin `Origin`. The token and query go to curl in a config on stdin, never in arguments or on disk; it ignores curlrc and proxies, follows no redirects, and refuses plain HTTP to anything but loopback. A 400 (wrong state) keeps it waiting; 401 or 403 stops it with the reason; it exits after one handoff or `--timeout` (300 s). The broker still holds the verifier and does the exchange.
- **Shared client ID.** `--preset linear` without `--client-id` uses `VP_LINEAR_CLIENT_ID`, then `SHARED_LINEAR_CLIENT_ID` in `oauth.rs`. That constant is empty until the maintainer registers a public Linear app (PKCE, loopback redirect, no secret), so today the flag stays required. A client ID from a throwaway test account must never go in it, since releases carry it.
- Renewal, the pending pair, store switching and backups work as for GitHub. `oauth.tsv` rows gained three trailing columns, the client auth, the issue time and the resource; older rows read them as empty and 0.

### `vp connect github --create-app`

`vp connect github --create-app --public-url URL [--listen ADDR] [--org ORG] [--name NAME]` uses GitHub's app-manifest flow. VP serves a page at URL that posts a prefilled manifest to GitHub. The owner clicks "Create GitHub App" once, and GitHub redirects back to URL/done with a code, which VP exchanges for the app's client ID. The start page is served only at `URL/?state=STATE`, the link VP prints, and the redirect must carry the same random `state`; the code must be alphanumeric. Without the first rule, any local process could fetch the state from the start page and complete the flow with a code for an app of its own. VP keeps only the slug, client ID and settings URL (`github-app.tsv`). The app's private key and client secret from that exchange are discarded, because the device flow needs neither. Manifests can't enable the device flow, so the last step is ticking one checkbox in the app's settings. `--listen` defaults to `127.0.0.1:8787`.

## Catalog (src/catalog.rs)

The secret catalog lists which secrets exist, by name only and never with their values.

`vp store list [SCHEME]` is for the owner, on the broker. `vp op list` is the same as `vp store list op`. It prints every field the connected stores can read, as its reference and readable name, and the `vp` secret it was added as, if any. Without SCHEME it covers every configured store and marks the active one. Pick a field and run `vp secret add <name> <reference>`: a 1Password reference works as printed (`op://vault/item/field`, stored as `op:op://…`), other stores' with their scheme (`aws:NAME#KEY`).

`GET /v1/catalog` is for agents. The machine endpoint (`vp serve --listen`, `endpoint.rs`) answers it on the broker's tailnet address. The caller is identified the same way as for `vp run`: by its address and its machine token, sent as Basic auth (`vp run` puts it in the URL in `VP_CATALOG`). An unregistered address gets 403, and a missing or wrong token gets 401. Refusals are JSON for agents that ask for it (`vp` does) and a plain message for curl. A registered machine sees every secret name with its own grant status, never another machine's, so an agent can ask the owner for what it lacks. Store items the owner hasn't added to VP are not listed, so agents never learn what else the vault holds; `vp store list` and the owner page show those to the owner. With `VP_UI_URL` set, each "not granted" row carries the owner page link that opens that grant. Each request is logged as one JSON line on stderr (time, remote, machine, status, entry count) and counts as the machine being seen.

`ip_matches` checks whether an address equals an entry in `machines.tsv`, which may be a single address or a CIDR.

## The owner page (src/ui.rs, src/ui)

`vp serve --ui ADDR` serves the owner's web page on the broker. It lists machines, grants (active, expired, revoked) and secrets (names only). From it the owner can:

- create grants (a provider preset or custom rules, a TTL, proxy or passthrough);
- add secrets from 1Password (or another connected store) references;
- revoke grants (one, several picked, or a whole machine's) after confirming;
- read the `vp audit` timeline with filters.

Creating goes through the same functions, the same state lock and the same `events.tsv` rows as `vp grant` and `vp secret add`. A banner at the top says when scheduled backups fail, are stale or are off.

The state also carries each grant's last use and each machine's last request, which `vp serve` keeps in memory as it follows the proxy log (see `audit::follow`), and the broker's health: proxy, secret stores and OAuth connections.

**Add machine** lists the `tag:agent` tailnet peers that are not registered yet (`GET /api/tailnet`), registers one as `vp machine import --yes` would (`POST /api/machine`), and shows the machine install command for `--listen`, with when each machine first fetched it. Adding a machine answers with that machine's own install command, which carries its one-time enrollment code; `POST /api/machine/code` re-enrolls one (`vp machine token`). The page shows each such command once and never stores it.

The server handles one request at a time, so the page's own revokes never race each other.

### Who can reach it

- It binds only to loopback or a Tailscale address (100.64.0.0/10, fd7a:115c:a1e0::/48). Any other bind address is refused, so the page is never on an address the open network reaches.
- A connection from an address registered as a machine gets 403, token or not, so machines never reach the page. The broker's own address (a connection whose source is the listener's address) is the broker, not a registered machine.
- Behind `tailscale serve` (loopback to loopback), the caller is the tailnet address tailscaled put in `X-Forwarded-For`, and a registered machine there gets the same 403. The header is only trusted on a loopback-to-loopback connection, and trusting a forged one can only turn a request away, never let one in.

### Authentication

An `/api/` request is the owner's when it carries either:

- **The owner token**: `Authorization: Bearer <token>`. The token lives in `$VP_STATE/ui-token` (created on first start, mode 0600) and is compared in constant time. The page reads it once from the URL fragment (`/#token=…`, which is never sent to the server or logged) or from a login box, keeps it in the browser's local storage, and removes it from the address bar right away. A 401 clears the stored token and shows the login box again.
- **The owner's tailnet login**, through `tailscale serve`: the listener is on loopback, `VP_OWNER` names the login (e.g. `you@github`), the request's `Tailscale-User-Login` equals it, and its `Host` is a `*.ts.net` name. tailscaled's serve proxy strips that header from incoming requests, sets it from WhoIs, and never sets it for tagged nodes, so machines (`tag:agent`) cannot sign in this way. The `Host` rule keeps a DNS-rebinding page in a browser on the broker itself from setting the header. `VP_OWNER` is ignored (with a warning at start) when `--ui` is not on loopback.
- That login counts only from tailscaled (`peer.rs`). The connection must be owned by uid 0: `peer::uid` looks the socket up in the kernel's table by its two ends, `/proc/net/tcp` and `/proc/net/tcp6` on Linux (the `uid` column, readable by anyone) and the `net.inet.tcp.pcblist_n` sysctl on macOS (`so_uid` of the `xsocket_n` that follows the matching `xinpcb_n`; the records are packed to 4 bytes). Without this, any process on the broker could send the header to loopback and act as the owner. The kernel records the uid that created the socket, so a process can't claim another's. A process running as root can still forge it, which is why root on the broker is outside what VP defends.
- macOS shows other users' sockets in `pcblist_n` only to root. So the launchd service starts `vp serve` as root with `VP_RUN_AS=UID:GID` (the `_vp` user). Before it touches the state, `vp serve` starts `vp _peer-helper` as root, which reads `PEER LOCAL` lines on stdin and answers each socket's owner uid (or `-`), then drops to `_vp` with setgroups, setgid and setuid and checks it can't get root back. The helper has no other input and opens no file or socket. On Linux nothing needs root, and `VP_RUN_AS` only drops privileges.
- A login from tailscaled is still refused when `X-Forwarded-For` is an address of the broker itself (loopback, or any address it can bind), or missing: tailscaled sets the owner's login for requests from its own node too, so any program on the broker could reach the page through `https://<broker>…ts.net/`. On the broker the owner uses the token. The 401 says which of the two refusals applied, and the page shows it on the sign-in box.

Anything else on `/api/` gets 401 `owner token required`.

### Cross-site requests

A POST without the bearer token must come from the page itself: `Sec-Fetch-Site: same-origin`, or an `Origin` equal to `https://<Host>` or `http://<Host>`. Otherwise it gets 403, so another site cannot make a signed-in browser revoke or grant. A request with the bearer header passes, since a browser cannot send that header cross-site without the page's own script.

### Response headers and escaping

Every response is sent with:

- `Content-Security-Policy: default-src 'none'; script-src 'self'; style-src 'self'; font-src 'self'; connect-src 'self'; base-uri 'none'; form-action 'none'` (only the page's own script, styles, fonts and API);
- `Cache-Control: no-store`, `X-Content-Type-Options: nosniff`, `Referrer-Policy: no-referrer` (the token fragment and state never end up in caches or referrers);
- `Connection: close`.

JSON strings are built by hand and escape `<`, `>`, `&` and control characters as `\uXXXX` besides `"` and `\`, so no value can close a script or HTML context. The client shows everything through `textContent` (its `el()` helper never sets HTML), because audit details carry request paths that agents chose.

Request heads and bodies are capped at 16 KiB, with a 5 s read timeout.

### What the page never holds

The page and its JSON never hold a placeholder, a secret's source or a real value. A new grant's placeholder stays on the broker: `vp run` on its machine fetches it. Store fields not added yet are listed by readable name and reference (`op://…`, what agents see in the catalog too); an already added one only by the secret it became. Store errors name items and containers, never values.

Each `/api/` request and every 403 is logged as one JSON line on stderr: `time`, `event: "ui"`, `remote`, `machine` (the registered machine, if any), `via` (`token`, `tailnet` or empty), `method`, `path`, `status`.

### API routes

| Route | What it does |
|---|---|
| `GET /`, `GET /grant?machine=&secret=` | The page. `/grant` links are printed by agents (`vp run`); the page opens the grant sheet with only that machine and secret picked, for the owner to check. |
| `GET /api/state` | Machines, grants, secret names, providers, backup, health, owner and install command (below). |
| `GET /api/audit?grant=&machine=` | The newest 2000 timeline lines (newest first) and `total`. |
| `GET /api/op` (also `/api/stores`) | Configured stores' fields by readable name (below). |
| `GET /api/website?secret=` | `host`: the host a grant of that secret gets without one, from its store item's website; empty when there is none. |
| `GET /api/tailnet` | Tagged peers not registered yet (`vp machine import`'s rule, never the broker), or no peers and the error without Tailscale. |
| `POST /api/grant` | Create a grant. |
| `POST /api/secret` | Add a store secret. |
| `POST /api/revoke` | Revoke grants. |
| `POST /api/machine` | `name`: register that tagged peer as `vp machine import --yes` would. 409 if already registered. Answers `machine` and `install`. |
| `POST /api/machine/code` | `name`: re-enroll the machine as `vp machine token` does. Its old token stops working; answers its new `install` command. 404 for an unknown machine. |

All writes run under the state lock (see `Ctx::lock`), like the CLI commands they mirror.

**`/api/state`**: `owner` is who is signed in and how (`via` is `tailnet` or `token`; `login` is `VP_OWNER`, empty when unset). `grants[].used` and `machines[].seen` are the newest use and request `vp serve` has seen (unix seconds, 0 if none). `machines[].token` is the machine's token state (`address`, `pending`, `expired`, `enrolled`, `revoked`, `invalid`): `expired` means its enrollment code no longer works, and `invalid` means its stored credential is unrecognized; both need a new install command. `MachineToken` parses the credential once when loading machines and supplies the CLI, owner page, authentication and proxy rendering. `machines[].installed` is when it first fetched the install command (0 if never). `install` is the agent install command for `--listen`: that address, or the broker's tailnet IPv4 when it binds every address; empty without `--listen`. Without a machine's one-time code it is a template with `vpe_…`. `providers` lists every built-in preset with a host: AWS (SigV4), Supabase and Jira, which need the grant to name the host, stay CLI-only, and `/api/grant` refuses `provider=aws`.

`health` is `{proxy:{ok,state,reloaded,error}, op:{connected,vault,error}, stores:[{scheme,name,label,active,error}], oauth:[{name,login,expires,error}]}`. `GET /api/health` returns the same health object, with the same owner authentication as `/api/state`. The proxy's `state` is the last reload outcome: `live` (full config loaded), `saved_not_live` (saved change could not be loaded; the previous config remains), or `paused` (fallback loaded, every grant paused). Before this process attempts a reload, it starts as `live` with `reloaded:0`, retaining the existing startup health behavior rather than claiming an unsaved change failed. The proxy is ok only when the state is `live` and its management API answers; `reloaded` is when the full config last loaded (0: none since start). The owner page labels a paused fallback independently of its diagnostic error. Each configured store is checked at most once a minute (rate limits; the page polls every 15 s), and again when its label changes. `op` keeps the shape older pages read.

**`/api/op`**: a field already added carries only `secret`, the secret it became, and `item`, a hash of its store item's reference, which the grant sheet groups by without learning the reference; one not added yet carries `ref`, which the page sends back to add it. Each field names its `store`. `connected` and `error` are about 1Password, which the page shows.

**`/api/grant`** (form-encoded): one or more `secret` and `vp grant`'s flags by name (`machine`, `provider`, `host`, `var`, `header`, `ttl`, `mode`, repeated `method` and `path`, `read_only=1`), never `placeholder`; unknown fields are refused. CLI errors end with usage text, so only their first line is returned. The answer has the first grant's `id`, `var`, `machine`, `host`, `mode`, `expires`, and `replaces`: the active grant on that machine for the same variable, which `vp run` no longer gives out; `grants` lists the same for every grant made.

**`/api/secret`** with `name` and `ref` (`op://vault/item/field`, or another configured store's `SCHEME:REF`): adds a store secret as `vp secret add` does. Only references to a connected store are accepted. Unlike the CLI, an existing name is refused (409) rather than repointed, so a tap cannot silently give that secret's live grants another value. The CLI repoints an ordinary secret, but refuses an OAuth connection's name too (see below).

**`/api/revoke`** with one or more `grant=ID`, or one `machine=NAME`: several grants are revoked together with one reload; ones no longer active are skipped.

Form bodies and query strings are percent-decoded with `+` as a space.

### Client behaviors (src/ui/app.js)

Plain JS, no build step. Tabs: Machines (home), a machine's page, Secrets, Activity, Usage, Broker. Fields newer brokers add (`machines[].seen`, `grants[].used`, `health`, `owner`, `install`, `/api/tailnet`) are used when present; a broker without `/api/tailnet` is handled.

- **Grant sheet**: one sheet ("Give MACHINE SECRET") that any page opens with its context picked. Secrets from one store item with two or more added fields are listed under the item's title, first as "All of ITEM", which grants them all, then one by one. The host comes from a preset or the item's website (`/api/website`), so only machine, secret and expiry show; host, header, methods, paths and variable sit under "Advanced" for narrowing. A field named like a cookie or session is sent in the `Cookie` header, and a grant of a login item's password says how to grant its session cookie instead. Picking a store field not added yet first adds it as a secret (as `vp secret add NAME REF`), then grants. A secret whose name names a provider (`openai-key`, `github-token`…) picks that preset until the owner chooses rules. The sheet describes in words what the grant will do. If a required field sits inside the closed "Advanced" section (the host of a secret with no preset and no website), the browser would block the submit with no visible reason, so the page opens the section, focuses the field and says why.
- **Grant links**: a `/grant?…` link opened before sign-in is remembered and opened after it.
- **Revoking**: with two or more active grants on a machine, each gets a checkbox to revoke several at once. One confirmation covers a single grant's Revoke and the selection, and says what loses access. On Secrets, revoking one secret across machines uses the same confirmation, listing each machine that holds it, all ticked; untick the ones that keep it. Escape closes the sheet, a menu, or an open confirmation.
- **Adding from a store**: the open "Add from 1Password" form is kept across refreshes so typing survives. Vault lists paths, not fields, so the owner types the field after the `#`. Install commands with a one-time code are kept only in the page's memory.
- **Broker tab**: shows each store's status and, when there are several, which one is active (where `vp connect` keeps OAuth tokens). With 1Password alone, labels read "1Password".
- **Refresh**: state and audit reload every 15 s while the page is visible and no menu is open. The store listing runs `op`, so it loads only at start and after adding a secret.

### Request allowances and usage

Active grants show their existing request-count and rolling 60-second use in the machine page's grant metadata. Only a reached limit gets a warning; unavailable counts get a short muted unknown line. `/api/state.budgets` is a broker-authenticated read of the live proxy's `/v1/budgets`, not a count inferred from audit swaps. Each grant snapshot includes configured `rate`/`max_requests`, `requests` admitted against its total limit, `window_requests`, conservative `retry_at`, `as_of` and a counter `generation`. The management credential and internal placeholder hash never reach the browser. Unavailable or mismatched state is unknown, never a zero balance. Grants without request limits show no accounting line.

Admission happens before a credential read, so a later store failure still consumes a request; refusals do not. Counters survive policy reload and run-session activation but reset on proxy process restart. A total limit needs a new grant or a proxy restart; a rolling window releases each admission after 60 seconds. These are secret-access request controls, not provider cost or billing controls.

The Usage tab shows grant-related requests by machine and grant, with UTC hourly buckets for today or the last seven UTC calendar days. `/api/audit.usage` is built server-side in the same retained-log pass as the sanitized timeline, before its 2,000-row browser limit and independent of its filters. Existing last-use/last-seen counters still provide the machine/grant timestamps; timestamps are not treated as request totals. One complete proxy request record is the request identity. Repeated transforms deduplicate within that record per grant/outcome; machine counts also deduplicate across grants. Separate records count separately even with identical timestamps/content. Outside-rules includes both historical event spellings and is separate from other rejections. A request may have more than one outcome, so outcome sums need not equal distinct requests.

Only grant-related annotated proxy records count: successful CONNECT setup, credential-free traffic, grant lifecycle/release rows and later direct use of passthrough values do not. Machine attribution comes from historical verified proxy metadata, not a current IP-to-machine lookup; missing metadata is `unattributed`. Source details and bodies are not added to summaries. The API scans all retained rotations, not the follower's 64 MiB startup tail. It opens stable file handles, deduplicates inodes and reads a bounded size snapshot, deferring unfinished lines. The existing cheap compact request-marker check runs before JSON parsing; malformed matching request lines are counted as skipped, and non-request lines are ignored. No persistent aggregation/checkpoint is introduced: restart reconstructs from the same retained files, rotation preserves them and pruning removes them. The UI uses a muted retained-log coverage line, showing skipped/unfinished counts only when nonzero; detailed counting and restart rules stay here rather than repeating on every card. History can have gaps and never claims complete or all-time coverage. Missing/unreadable history is a warning, distinct from an existing empty log. Default log retention is the active file plus ten 64 MiB rotations, adjustable through the existing `VP_LOG_MAX`/`VP_LOG_KEEP` controls.

## Guided setup (src/setup.rs, src/ui/setup.js)

`/setup` on the owner page walks a new owner through setup one step at a time: a first key, from a password manager connected on the page (there is no way to type a key in), the network, and the first machine. Granting stays on the main owner page. The page takes the owner token from the URL fragment like `/`. Every step's state is derived from the broker on each `GET /api/setup`, so the page is resumable and safe to re-run: keys are done once a secret exists; network once a machine exists or the owner confirmed it; and the machine step once a machine enrolled. `/api/state` carries the same summary as `setup`, and the main page shows a "Continue setup" line until it is done.

The machine step, Pair a machine, lists the broker's tailnet peers from `tailscale status --json` in `GET /api/setup` as `network.tailscale.peers`: each one's name, tailnet IPs, OS, whether it is online and whether it has the machine tag, online and tagged peers first. It leaves out the broker, peers already registered under that name, and peers on an OS with no vp build (`hidden` counts those). Unlike Add machine on the main page it is not limited to `tag:agent` peers, because the owner picks the machine by hand: the page sends the peer's name and its tailnet IPs to `POST /api/setup/machine`, as if the owner had typed them. Its answer is the machine's install line; the page shows `network.pair`, the pairing line (`/v1/install?pair`), with the one-time code to type at its prompt, and the install line with the code in it under Other ways to pair. Once the machine enrolls the page says so and waits for the owner to go on to the grant; `POST /api/machine/code` gives a machine whose code expired, or whose command the owner lost, a new one.

Secrets entered on the page travel only in POST bodies and stay on the broker:

- Store settings connected on the page are checked first, by running `vp store list SCHEME` with them, and saved to `$VP_STATE/setup/stores.env` (0600) only when that works. `store::setting` reads a store's settings from the environment first, then that file, and `store::saved_env` passes the file's values to `op`, `bws` and `aws`. The proxy gets them too: `vp supervise proxy` starts iron-proxy with them and restarts it when the file changes. A store set in `/etc/vp/broker.env` by the installer can't be changed from the page (409): the installer owns it. `GET /api/setup` returns non-secret settings and only whether each token is set.
- `vp backup` leaves out `setup/`, so tokens saved there are never in a backup, and `vp restore` keeps the current broker's.

The server log records only the method and path of each API call, as for every owner page call. `tests/smoke/44-setup.sh` runs the whole flow on a fresh broker with its own proxy and a stand-in tester site.

## Restarts (src/supervise.rs, src/ui.rs)

`vp serve` and the proxy read `/etc/vp/broker.env` (root only) once, when their service starts them, so a change there needs a restart. Store settings saved by the owner page (`$VP_STATE/setup/stores.env`) don't: they are read on every call, and the proxy's supervisor restarts iron-proxy when that file changes. Neither does installing a store's CLI (`op`, `bws`, `aws`) later: `vp serve` looks it up on its `PATH` each time and probes each store again every minute (`VP_HEALTH_INTERVAL`).

- `vp restart [proxy|serve|all]` is handled by the broker's `/usr/local/bin/vp`, which asks for sudo: one `launchctl kickstart -k system/LABEL` per service on a Mac (`kickstart` takes one target), `systemctl restart` on Linux. It waits for both ports, then runs `vp check`. The binary itself refuses it.
- The owner page's Restart needs no root. Both services restart when they exit (`KeepAlive`, `Restart=always`). `POST /api/restart` appends a `restarted` row with who asked (the owner's tailnet login, or "the owner token") to `events.tsv`, so `vp audit` and Activity show it; writes `$VP_STATE/restart-proxy`; and exits `vp serve` a second later. `vp supervise proxy` notices the file's new time within a second, stops iron-proxy and exits, so the service starts it again with `broker.env` read anew. On a Mac `vp serve` exits on its own: its root `_peer-helper` ends when its stdin closes, so the log pipe closes and launchd sees the job end. The page then polls `/api/state` until `broker.started` (when this `vp serve` started, in milliseconds) changes.
- `/api/state`'s `broker.settings_changed` is true when the file in `VP_BROKER_ENV` (the services set it to `/etc/vp/broker.env`) is newer than the running `vp serve`; the Broker tab then says to restart.
- The broker's `vp` command runs every other command as the service user with only the store settings from `broker.env` (the keys in `store::SETTINGS`, `VAULT_CACERT`, and `VP_OP`, `VP_BWS`, `VP_AWS`, listed in `--preserve-env` in both installers; on a Mac through `/usr/local/lib/vp/launch cli`, which also passes the services' `PATH`), so `vp op list`, `vp store list|switch` and `vp check` see the stores the installer set. A new store setting needs adding there too.

## Audit log (src/audit.rs)

`vp audit [--json] [--grant ID|PLACEHOLDER] [--machine NAME]` prints one timeline per grant and machine, oldest first, as tab-separated columns `TIME GRANT MACHINE EVENT DETAIL STATUS`. `--json` instead emits JSONL, one object per line with no header or array wrapper: `time` is integer Unix seconds; `grant`, `machine`, `event`, `detail` and `status` are strings. Diagnostics stay on stderr. Filters work in either format. The owner API uses the same row serializer, returning the newest rows first; JSONL retains oldest-first timeline order.

`vp audit export` writes one full JSONL snapshot to `VP_AUDIT_EXPORT_DIR` and optionally uploads it to `VP_AUDIT_EXPORT_TO`. Both are opt-in: without either variable, `vp serve` starts no exporter, and the export command refuses. When enabled, a separate worker exports immediately and then waits `VP_AUDIT_EXPORT_INTERVAL` seconds after each attempt, without blocking grant expiry or requiring the owner UI. Each uniquely named snapshot repeats earlier rows still retained in the timeline; this is not a cursor or an exactly-once event stream. Log rotation and pruning affect the next snapshot just as they affect `vp audit`.

The destination directory is private (0700), files are private (0600), and canonical paths inside broker state are refused, including symlinks into it. A per-directory advisory lock prevents overlapping exporters. A snapshot is streamed to a private temporary file, flushed and synced, then atomically renamed; a failed read/write never publishes a partial snapshot or removes an earlier one. `VP_AUDIT_EXPORT_TO` is validated first, before the lock or any local file, so a bad destination publishes nothing. With a destination, a snapshot is published together with an empty `.NAME.pending` marker (created before the rename) that is removed once the upload succeeds. An upload failure keeps the completed snapshot and its marker. The next attempt retries the newest snapshot that still has a marker, under its original name, and takes no new snapshot, so a persistent remote failure keeps one file instead of writing a full file every interval; a later attempt after a success takes a new full snapshot. Any older snapshot with a marker is deleted together with its marker (the newest holds the same retained timeline or more), and a marker whose snapshot is gone is removed. Snapshots without a marker (uploaded, written before the marker existed, or exported without a destination) are never touched: their retention is the owner's responsibility, and there is no remote deletion.

S3-compatible uploads reuse curl's SigV4 support and the backup transport's `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`, optional `AWS_SESSION_TOKEN`, and `AWS_REGION`/`AWS_DEFAULT_REGION` (default `us-east-1`). Credentials go through curl's stdin configuration, not process arguments. Audit upload only sends PUT: it never lists or deletes bucket objects and does not run backup retention. Destination URLs cannot contain a user part, query, fragment or whitespace; use a bucket/prefix plus environment credentials, not a presigned URL. Remote error bodies and credentials are not logged. Exported rows use the existing sanitized timeline path; no placeholder or credential value is added. The leak sweep checks JSONL and both local and uploaded snapshot fixtures outside `.state`.

### Sources

The timeline joins three sources, all read when the command runs:

- `events.tsv` in the state directory. `vp grant`, `vp revoke` and `vp secret rm` append one row per grant `issued` and `revoked`; `vp serve --listen` appends one `released` row per passthrough release, before it hands the value to `vp run`. Rows are written by `audit::row` and `audit::append` (the file is created with mode 0600). Each row carries what the timeline shows about the grant: time, event, grant ID, machine, an empty agent column, secret, variable, host, encoded methods and paths, and expiry. It never carries the grant's placeholder or its value. Because the row is self-contained, a grant's history still reads after `vp prune` drops the grant from the store. Times have nanoseconds (`secs.nnnnnnnnn`) so grant events can be ordered against proxy requests in the same second. The fifth column held a per-agent label in older logs; it is read and ignored, so old files still parse. `events.tsv` is never rotated.
- The grant store: it supplies grants issued before `events.tsv` existed, revocations from before it existed (any revoked grant with no logged `revoked` row gets one at its `revoked` time), and expiries, which nothing logs. An `expired` entry is added when a grant's expiry has passed, unless it was revoked before it expired.
- iron-proxy's JSON log: `VP_AUDIT_LOG`, else `$VP_STATE/audit.log`, plus the files `vp log` rotated it into (`audit.log.1` is the newest, higher numbers are older). These hold every request that carried a grant's placeholder. If there is no log at all, `vp audit` warns on stderr and shows grant events only.

### Which proxy lines count

Only lines with `"msg":"request"` that contain transform annotations (`request_transforms[].annotations`) name a grant; everything else is skipped, as are lines that are not UTF-8 or not JSON. How each transform names a grant:

- `secrets` (swaps): each `swapped[].id` is the grant ID that VP renders on each secret entry (our iron-proxy patch 0003) and gives a `swapped` event. Each ID in `unmatched` is a grant whose placeholder the request carried outside the grant's host/method/path rules; the request was forwarded without the real value, shown as `not-swapped:outside-rules`. `rejected_id` with `reject_reason` (default `required`) gives `rejected:<reason>`.
- `deny_tokens` (rejections): `token_id` and `reason` give `rejected:<reason>`.
- `aws_auth` (SigV4 grants): `id` means the entry re-signed the request (`swapped`), or rejected it, for example for a missing signature, when `rejected` is set (`rejected:<reason>`). `unmatched` lists grants whose placeholder appeared outside their rules (`not-swapped:outside-rules`).

DETAIL is `METHOD hostPATH` with the path masked; STATUS is the upstream status code when there is one, else the proxy's `action`.

### What is never shown, and why

The timeline never shows a placeholder: grants are shown by ID, and the `--grant` filter accepts a placeholder only to translate it to its ID, which works only while the grant is still in the store. Any placeholder in a request path is masked as `ph_***` (iron-proxy patch 0004 already masks it in the log; VP masks again as defense in depth). Masking replaces every placeholder currently issued, and also anything shaped like one: a token that starts with `ph_` followed by letters, digits, `_` or `-`. It only masks a token that starts with `ph_`, not a word that merely contains it such as `graph_x`. Real secret values never reach the log, because iron-proxy records the path before it swaps anything. A `released` row's detail is only `SECRET as VAR`, the variable and the secret it came from; the value is never logged.

### Who made a request

The caller's `remote_addr` (`1.2.3.4:5678` or `[fd7a::1]:5678`, port stripped) is resolved to the registered machine whose IPs or CIDRs contain it; IPv4-mapped IPv6 addresses are compared as IPv4. If no machine matches, the raw address is shown (`-` when empty). With `--machine`, a machine's timeline holds the requests it made plus the events of grants bound to it.

### Ordering and memory

Memory stays flat however long the log is. The log files are read line by line, oldest file first, and merged with the grant events, which are held in memory (one row per grant event). Grant events are sorted with a stable sort, so events with equal times keep their order, and an event comes before a request with the same time. Proxy request lines arrive almost, but not exactly, in time order, so the newest `REORDER` (4096) matching requests are held in a buffer keyed by time and then by read order (equal times keep the log's order) and released oldest first.

### Reading across rotation

`vp log` may rotate while `vp audit` opens the files. The set of files opened counts only when, after opening, each name still refers to the same file (same device and inode) and the list of names has not changed; otherwise it retries, and gives up after ten rotations in a row. A file already open keeps being read across a rotation.

### `vp log FILE`

`vp log FILE` copies stdin (iron-proxy's output) to stdout and appends it to FILE (mode 0600). When the next line would take FILE past `VP_LOG_MAX` (default `64M`), it rotates: the file past `VP_LOG_KEEP` (default 10, at least 1) is deleted, FILE.N becomes FILE.N+1, and FILE becomes FILE.1. This process is the only writer and rotates only between whole lines, so no line is lost or split while the proxy writes. If stdout (the console) goes away, echoing stops but writing to the file continues: the console may go away, the file must not.

### Last used and last seen (`vp serve --ui`)

While `vp serve` runs, it keeps in memory, for the owner page, the newest time each grant was used (a swapped request or a passthrough release) and each machine was seen (a proxied request, a `vp run` fetch or a catalog call), one entry each. `audit::follow` seeds this from the `released` rows in `events.tsv` and from the end of the current proxy log, then follows the log in the background as the proxy writes it, polling once a second; nothing is rescanned. At start it reads at most the last `FOLLOW_TAIL` (64 MiB) of a log that already exists, starting from its first whole line. A line still being written is held until its newline arrives. When the log is rotated or removed (the path now names a different device/inode), it finishes the old file, then opens the new one. When the file is truncated in place, it starts over from the beginning. It rereads `machines.tsv` when its modification time changes; if that fails, it keeps the machines read before.

### Time parsing

Proxy times are RFC 3339 (`2026-11-18T05:17:32.123+01:00` or `…Z`), converted to unix seconds and nanoseconds with Howard Hinnant's days-from-civil algorithm.

## Backups (src/backup.rs)

`vp backup` and `vp restore` put the broker's whole state directory in one encrypted file.

### Usage

- `vp backup init`: create the backup key pair and print its private key once (see Encryption).
- `vp backup OUT` (or `-` for stdout): write one backup.
- `vp backup run`: the scheduled job (see Scheduled backups).
- `vp restore --key FILE|SCHEME:REF [--force] IN|-`: restore (see Restore).

### What a backup holds

Every file under `$VP_STATE`: grants, machines, secrets, `events.tsv`, `oauth.tsv`, the vault files, iron-proxy's CA and the management token, `audit.log` and `vp.log`. Excluded:

- `bin/`: the built iron-proxy, rebuilt by setup.sh; restore keeps the existing one.
- `.lock` and temporary files (`*.tmp`).
- `backup.status`: it describes this broker's backups, not the state they hold.
- Rotated logs (`audit.log.1`, `vp.log.1` and on, up to 640 MB each by default). Copy them separately to keep proxy history older than the current log.

Logs (`*.log`) are cut at their last complete line. Grant timelines come from `events.tsv`, which is never rotated, so they survive whole. Only regular files are included; file names containing a tab or newline are refused.

OAuth connections' tokens live in 1Password (`oauth.rs`), so a backup of any age restores a connection that still renews: the backup holds only the item's reference.

### Consistency

Every command that writes the store holds `$VP_STATE/.lock` (`Ctx::lock`), and so does `vp serve` while it renews an OAuth token. The backup reads all files under the same lock, so it never sees a grant without its `issued` event. iron-proxy's log is appended outside the lock; it only gains lines, which is why logs are cut at their last complete line.

### Encryption and key handling

Backups are post-quantum. Each is sealed to the X-Wing public key in `$VP_STATE/backup.pub` (ML-KEM-768 combined with X25519, the `x-wing` crate): a fresh encapsulation gives a 32-byte key for that file alone, and AES-256-GCM (`ring`) encrypts the archive with it, authenticating the header and the encapsulation too. The file is `vp-backup-xwing 1\n`, the 1120-byte encapsulation, then the ciphertext and tag. A changed or truncated backup fails to restore. Breaking it needs both ML-KEM and X25519 broken, so a copy stored now stays closed to a future quantum computer.

`vp backup init` makes the pair and prints the private key once, as `vp-backup-key-1:` and 64 hex digits (the X-Wing seed). Nothing writes it to disk: the owner saves it in their password manager, and the broker can write backups but never read them. `vp restore --key` takes a file holding it or a password manager reference (`SCHEME:REF`) that returns it. `init` refuses when `backup.pub` exists.

Brokers from before this have `$VP_STATE/backup.crt` (`openssl cms`, AES-256-GCM to a P-256 certificate) and the private key in `/etc/vp/backup.key` (`VP_BACKUP_KEY`). They keep writing that format until the owner runs `vp backup init`, which replaces `backup.crt` with `backup.pub`. Until then `vp check` and the owner page warn that P-256 isn't post-quantum. `vp restore` still opens the old format with the old PEM key file, and the owner page says when that file is still on the broker.

A backup file is written as `OUT.tmp` with mode 0600 and then renamed into place.

### Format

Before encryption: a line `vp-backup 1<TAB><unix time>`, then for each file a line `<length><TAB><octal mode><TAB><relative path>` followed by its bytes. On restore, paths must be non-empty and made only of normal components (no `..`, no absolute paths), and lengths must fit the data; anything else is rejected as "not a vp backup".

### Scheduled backups

`vp backup run` is the scheduled job (vp-backup.timer, install/broker.sh). It writes `broker-<UTC time>.vpbak` into `VP_BACKUP_DIR` (default `$VP_STATE-backups`, mode 0700), keeps the newest `VP_BACKUP_KEEP` (default 48, 1 to 1000) there, and copies the new file to `VP_BACKUP_TO`, which also keeps the newest `VP_BACKUP_KEEP`. `VP_BACKUP_DIR` must not be inside the state directory, or every backup would carry the ones before it. The time stamp looks like `20261119T143005Z`: it sorts by time and needs no quoting in a shell or a URL.

`VP_BACKUP_TO` is one of:

- `[USER@]HOST:DIR`: another machine (a tailnet peer) over `ssh`. The far side needs only a POSIX shell and coreutils: no rsync, no agent. The file is written under a temporary name, moved in, then old ones pruned.
- `/DIR`: a mounted disk or share, handled the same way with a local `sh`.
- `https://HOST/BUCKET[/PREFIX]` (S3-compatible, path-style) or `s3://BUCKET[/PREFIX]` (AWS, in `AWS_REGION`, default us-east-1): uploaded, then all but the newest `keep` under the prefix deleted. Requests are signed by curl's `--aws-sigv4` with `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY` and optionally `AWS_SESSION_TOKEN`. The credentials are passed to curl on stdin (`-K -`), never in argv, so they don't show in the process list.
- `sh:COMMAND`: any command, run with `VP_BACKUP_FILE` (the new backup) and `VP_BACKUP_DIR` set; retention there is the command's business. Because the command text may hold a password, the owner page and the log show only its first word (`sh:WORD …`).

For `HOST:DIR`, ssh finds `~/.ssh` through the passwd entry, not `$HOME`. The vp user's home is the state directory, while the backup job's ssh setup lives in its own `HOME` (broker.sh), so VP passes `-F $HOME/.ssh/config` explicitly when that file exists.

The output of each copy is logged; a failure reports its last line. Each run records its outcome in `$VP_STATE/backup.status` (written privately), which the owner page shows; a failure also fails the run (exit 1, `vp: backup run FAILED: …` in the log).

### Status on the owner page

`state` is `off` (no backup key), `never` (no successful run yet), `failed` (the last run failed), `stale` (no success in a day, `STALE` = 86400 s), `local` (working, but no `VP_BACKUP_TO`: a lost disk loses the backups too) or `ok`.

### Restore

The backup is decrypted with the private key, written into a sibling directory `<state>.restoring`, and then swapped in. If the state directory already holds a broker's state (anything besides `bin` and `.lock`), restore refuses without `--force`; with it, the current state is kept aside as `<state>.pre-restore-<unix time>`. The built iron-proxy in `bin/` is moved into the restored state, since backups don't carry it. Files are recreated with their recorded modes and fsynced, and the state directory is set to 0700.

Everything that can fail happens before the live state is touched: the hashes of every placeholder the current state ever issued (the ledger, held grants and `events.tsv`) are appended to the staged ledger, and the staged files and directories are fsynced. Only then is the state renamed aside (a name already taken gets a `-1`, `-2` suffix, so two restores in one second never collide), `bin` moved over, the staged directory renamed into place and the parent directory fsynced. If any rename fails, the moved items go back and the old state is renamed back, so a failed restore leaves the current state as it was, `bin` and `diagnostics` included. Afterwards restore prints counts, OAuth notes, and renders the proxy config.

## Listings (src/list.rs)

`vp list [--json] [--mine]` shows what a machine can use, in two views that say which one they are.

- On the broker (its state directory holds `grants.tsv` or `secrets.tsv`), the owner's view: every machine's grants. `--json` gives the same rows as JSON (`"view":"owner"`), including each grant's machine. On a terminal, a one-line hint on stderr says which view this is; scripts read only the rows on stdout.
- On any other machine (the machine client's `vp list`, `vp_machine::run::list_mine`), or anywhere with `--mine`, the machine's own view, which it asks the broker for (`GET /v1/list` on `vp serve --listen`, authenticated with the machine's token, like `vp run`). It shows what this machine has been granted (variable, secret, provider or host, rules in plain words, expiry), grants that ended recently, and the other secrets added to VP that it could ask the owner for, by name only, with a grant link for the owner when one can be made. Store items the owner hasn't added to VP are never listed, so agents don't learn what the vault holds. It never shows values, placeholders, or other machines' grants, and a machine added under a removed machine's name never sees that machine's grants: `vp machine rm` revokes the machine's active grants and records when it was removed (`removed.tsv`, one `NAME\tUNIX_SECONDS` row each), and the machine's view drops grants that ended by then. The owner's view keeps them. `--json` is meant for agents.

Neither view's JSON ever includes a grant's placeholder. Refusals (no token, wrong machine, broker unreachable, …) are `Refusal`s: with `--json` they print as one JSON object on stderr.

Rules are rendered in plain words, e.g. `GET or HEAD on /v1/x or /v1/y; or POST on any path`. The provider column is the built-in preset whose host the grant uses, or AWS for SigV4 grants. Text tables are aligned columns two spaces apart, indented by two.

## No tailnet (`--no-tailnet`)

Without a tailnet or WireGuard, the link between a machine and the broker carries the enrollment code, the machine token on every proxy connection, placeholders and passthrough values, so it must be encrypted:

- `vp serve --listen` speaks TLS 1.3 when `VP_TLS_CERT` and `VP_TLS_KEY` are set, and refuses a public or every-address bind (`0.0.0.0`) without them. Private, link-local, loopback and tailnet (100.64.0.0/10) addresses stay plain HTTP.
- iron-proxy's tunnel listener speaks TLS 1.3 with `IRON_PROXY_TUNNEL_TLS_CERT` and `IRON_PROXY_TUNNEL_TLS_KEY` (patch 0015).
- The certificate is signed by the broker's own CA, the one machines already trust for swapped requests, so `vp` verifies the broker against `VP_CA` alone, never the system store. When `VP_BROKER` or `VP_PROXY` is `https://`, `vp run` starts `vp up`'s local relay and points programs at it: the relay adds the machine token and speaks TLS to the broker, so programs need no proxy TLS support and never see the token.
- The install line pins the broker certificate's public key (`curl --pinnedpubkey`), and the installer it fetches carries the CA, so the first contact is checked too.
- `vp grant` refuses an `http://` host when `VP_BROKER` is `https://`: a broker on the internet would send the real value across it in plain text.
- `vp machine add NAME any` registers a machine for every address: its token alone identifies it. Such a machine never matches by address, so it has no token-less mode, a request without a token is refused without naming any machine, and the audit names it from the proxy's verified client annotation.
- On a TLS broker that has such a machine, a request from an address no machine is registered for, with no token or an unknown one, gets `no_token` or `bad_token` (401) and the places `vp` reads the token from, instead of `not_registered` and a `vp machine add <that address>` hint: behind NAT or on a host with no fixed address (an Amp orb), the address means nothing, and registering it would be the wrong fix.
- Both listeners admit connections in two stages (`Gate` in `src/endpoint.rs`, iron-proxy patch 0016). Every connection costs a thread (a goroutine in the proxy) before any authentication, and behind a forward that gives every caller one address (boxd's raw forwards) a limit per address would let one host lock out every machine, so the first stage doesn't count addresses at all.
  - **Waiting to authenticate:** from accept until the TLS handshake and the request head are read. At most 64 connections on the machine endpoint and 128 on the proxy; when the pool is full, the oldest waiting connection is closed to make room, and any connection still waiting after 5 s is closed. A real machine's request finishes this stage in one round trip, so it is evicted only if the pool's worth of newer connections arrive before its head does.
  - **Admitted:** keyed by the credential the head presents (the machine token or enrollment code), else by the caller's address, as a tailnet machine sends no token. At most 256 at once on the machine endpoint and 32 per credential; 512 and 64 on the proxy, since one machine's parallel package installs go through it. A connection over either limit is closed. The machine endpoint serves one request per connection, and a request that takes the state lock (`POST /v1/enroll`, `POST /v1/run`, recording an install) first checks its credential without the lock, so a made-up token holds its slot only for the instant it takes to refuse it, never while the owner's `vp apply` or `vp secret paste` holds the lock (`tests/vm/notailnet.sh` holds the lock and sends 300 made-up codes). A real credential can still wait for the lock, within its 32. A proxy tunnel can last for hours, so the proxy admits only a `Proxy-Authorization` whose SHA-256 is a live machine token: `vp` renders every enrolled, unrevoked machine's token hash into `deny_tokens` as `clients_sha256` (`{{CLIENTS}}`). On the TLS listener (`--no-tailnet`) a connection with a missing or unknown credential, and every SOCKS connection, is never admitted: it stays in the waiting pool, so the 5 s deadline and eviction still apply to it. On a tailnet listener such connections are admitted by address, as before.
  - **What a flood can still do:** an unauthenticated host can't hold slots any more, but one that opens connections faster than the pool size per round trip (about 640 a second against a machine 200 ms away on the proxy, 320 on the machine endpoint) keeps evicting real machines' connections before their heads arrive. Only a front that filters by real address, or real addresses through the forward, stops that. The limits are for availability only: they never decide who may use a secret.

The `unexpected_cfgs` lint lists `cfg(fuzzing)` because `cargo fuzz` builds with `--cfg fuzzing`, where the library gains `fuzz` (`src/fuzz.rs`), the fuzz harnesses. The release profile sets `strip = true`.

## Setup commands (src/secret.rs, src/machine_key.rs, src/check.rs, crates/vp-machine/src/pair.rs, crates/vp-machine/src/check.rs)

- **`vp secret add NAME REF`** takes only a password manager reference. It refuses `file:` and `env:` sources, also inside a signing source, with the step that saves the key in a password manager instead. There is no command, page or installer flag that gives the broker a key's value. On a broker from before that rule, `vp secret rm`, `vp secret add` pointing NAME elsewhere and `vp store switch` delete the old `VP_STATE/vault/NAME` file, and only that file. `vp connect rm` deletes the connection's item in the store before it returns a reload error.
- **`vp machine add NAME IPS --grant SECRET[=PROVIDER]`** grants the secret to the new machine with the preset named PROVIDER, or named like the secret. It reads presets through `presets::find` only. A secret named like no preset needs `=PROVIDER`.
- **`vp machine key`** makes a reusable enrollment key (`vpk_`), printed once. `machine-keys.tsv` keeps only its SHA-256, the uses left, the expiry, the name prefix and the grants. Each `POST /v1/enroll` with it creates machine `PREFIXn` for any address, with its own `vpm_` token and the key's grants (capped at `--grant-ttl` when set, and at the `?after=` deadline when the enroll call carries one: the deadline is saved after the machine row and before the grants, and the undo below drops it too), and takes one use. The enrollment is all or nothing: the grants are validated before anything is written, and a grant that still fails to record (an unwritable audit log, say) is undone, by revoking its partial grants, dropping the new machine and giving the use back, so the retry takes the same name and the same slot; if the undo itself fails the error names the machine to `vp machine rm`, and the use stays spent. A live key also fetches `/v1/install`, `/v1/vp` and `/v1/ca.crt`, like an enrollment code.
- **`vp pair`** and the pairing line keep the enrollment code out of an agent's transcript. `/v1/install?pair` is served to any address with no credential in it. It asks for the code on `/dev/tty` and stops when there is no terminal, so an agent that runs it gets nothing. The client build, the CA and the plain installer still need a credential. `vp pair` refuses a code passed as an argument, since that would land in shell history and an agent's log.
- **`vp check [--json]`** runs on the broker (the proxy, the machine endpoint, each secret's source, machines, grants and backups) and on a machine (the token, the broker, the CA, the proxy and the machine's grants). Each check is `ok`, `warn` or `fail` with the next step, and it exits 1 when one fails. `--json` prints `{"view","ok","checks":[{"name","status","detail","next"}]}` for agents. On the broker the endpoint check is only a warning, since a NAT that doesn't loop back hides it from the broker itself.

## Fuzzing (fuzz/Cargo.toml)

`cargo +nightly fuzz` builds `fuzz/fuzz_targets/vp.rs`, a thin binary that hands each input to `vp::fuzz::run`, with `--cfg fuzzing`, where the `vp` library gains `fuzz` (`src/fuzz.rs`), the harnesses. Run them with `fuzz/run.sh`.

## Provider presets (src/presets.rs)

`vp grant --provider NAME` uses a built-in preset to fill in what a grant would otherwise spell out by hand: the API host, where the client puts the key (a header, or a SigV4 signature for AWS), the variable the provider's SDKs and CLIs read it from, and narrow method/path rules. `vp providers` lists them, with any saved from an OpenAPI document.

With no approvals in v1, those rules are the main limit on what a live grant can do. So each preset allows the everyday calls and leaves out account administration and anything that moves money out or opens persistent access.

Explicit flags win over the preset: `--host`, `--header` and `--var` replace the preset's value. `--method` (or `--read-only`, meaning GET and HEAD) narrows each preset rule to those methods, so it never widens a preset: GitHub with `--method POST` still writes only issues and pull requests. `--path` narrows too: each preset rule keeps only the part of its paths under the given path (`within` in `src/presets.rs`: segment by segment, a literal or narrower glob wins, and a pair it can't intersect exactly is dropped), so `--provider github --path '/repos/o/r/*'` reads that repository and writes its issues and pulls, and still can't POST to its hooks or deploy keys. A path the preset allows nothing under is refused; to use a preset's header and variable for other rules, drop `--provider` and name them. A preset rule open to any path (AWS) takes the given path as is. In a preset's rules, an empty method or path list means any.

Paths are matched segment by segment (iron-proxy patch 0013): `*`, `?` and `[...]` each stay within one segment, as in Go's `path.Match`, so `/repos/*/*/issues` needs exactly two segments between `repos` and `issues`, and `/0*` matches `/00` but not `/0/x`. A pattern ending in `/*` means the path before it and everything below: `/v1/*` matches `/v1`, `/v1/` and `/v1/a/b` but not `/v1x`, and `/*` matches every path. Its base may hold globs too, matched against the same number of leading segments: `/repos/*/*/contents/*` matches `/repos/o/r/contents/a/b` but not `/repos/o/contents/a`. An empty segment (`//`) is matched only by an empty one, so `*` never stands for a missing segment: `/anything/*/sub/*` doesn't match `/anything//sub/x`, which upstreams read as `/anything/sub/x`. Nothing else spans segments: `/mcp*` matches `/mcp` and `/mcpx` but not `/mcp/`, so an MCP endpoint and its subpaths need `/mcp/*`. A request path holding a backslash (`\` or `%5C`) or a `;` (or `%3B`) matches no rule, since some upstreams read a backslash as `/` and drop `;params` from a segment, so `/*0` would reach `/` through `/;0`. Segments are split where the request has a literal `/`, then percent-decoded, as an upstream that doesn't decode `%2F` reads them: an encoded slash stays inside its segment, and no pattern segment matches a segment holding one. So `/x/a/b` never matches `/x/a%2Fb` (a different resource to GitLab-style APIs, for project IDs and ref names), while `/x/*` still matches `/x/group%2Fproj/issues`, which is below `/x` however the upstream reads it. `vp list` and the agent's refusal message say the same in plain words: `/v1/*` reads `/v1 and below`, and `/*` reads `any path`.

What each preset allows:

- **openai**: bearer key. Inference and model listing; no files, fine-tuning, batches, vector stores or `/v1/organization` (admin keys, users, projects), and no DELETE.
- **anthropic**: `x-api-key`. Messages (with token counting and batches) and models; no Files, Skills or Admin API (`/v1/organizations`), and no DELETE. It also allows `GET /api/claude_code/settings` and `GET /api/claude_code/policy_limits`, which Claude Code reads with the key at every start; the rest of `/api` (telemetry, feature flags, event logging) stays refused.
- **github**: `Authorization: Bearer` or `token`, from a personal access token or a `vp connect github` OAuth connection alike. Reads anything the token can; writes only issues, pull requests and their comments and reviews. No gists, repo settings, webhooks, deploy keys, collaborators, merges, deletes or GraphQL.
- **stripe**: bearer (the official SDKs; `curl -u sk_...:` Basic auth works too). Reads anything; writes only what brings money in: customers, catalog, checkout, payment and setup intents, invoices, subscriptions. No refunds, payouts, transfers, Connect accounts, webhook endpoints or DELETE.
- **aws**: SigV4. It has no host, so the grant must name one (AWS endpoints are per service and region). The client signs with the placeholder as `AWS_ACCESS_KEY_ID` and any secret key, and the proxy re-signs with the real key pair (iron-proxy's `aws_auth`). The secret's value is JSON with `AccessKeyId` and `SecretAccessKey` (the shape `aws iam create-access-key` prints). AWS APIs mostly POST reads and writes alike, so the real limit is the key's IAM policy; `--read-only` (GET, HEAD) fits REST services such as S3.

- **gemini**: `x-goog-api-key` (Google AI Studio key). Generating, embedding and counting tokens on models, and listing models (`/v1beta/models` and `/v1/models` and below); no Files API, tuned models, cached contents or DELETE.
- **openrouter**: bearer. Chat, completions and embeddings (POST), and reading models, generations, the key's own limits, credits and providers; no key management (`/api/v1/keys`), no buying credits, no DELETE.
- **mistral**: bearer. Chat, FIM, agent completions, embeddings, moderation and OCR (POST), and listing models; no files, fine-tuning, batch jobs or DELETE.
- **groq**: bearer. Chat, responses, embeddings and audio under `/openai/v1` (POST), and listing models; no files, batches or DELETE.
- **xai**: bearer. Chat, completions, messages, embeddings, image generation and tokenizing (POST), stored responses (GET, POST), and reading models and the key's own info; no files, batches or DELETE.
- **linear**: `Authorization` with the bare key. `POST /graphql` only: Linear has one endpoint, so the preset can't tell reads from writes or admin mutations; give it a key with only the scopes the agent needs (Linear's read, write, issues:create, comments:create). No OAuth token or revoke endpoints.
- **slack**: bearer (`xoxb-` bot token). A list of Web API methods: posting, updating and scheduling messages, reading history, replies, channels and users, reactions, file uploads, message search, team, bot and emoji info. No `admin.*`, invites or kicks, deleting messages, revoking the token or app manifests.
- **notion**: bearer (integration token). Reads anything; creates pages and comments, queries databases and data sources, searches, and edits pages and blocks (PATCH). No DELETE (archiving blocks), no creating or changing databases, file uploads or OAuth.
- **sentry**: bearer (auth token), on `sentry.io` (US; name `de.sentry.io` with `--host` for the EU). Reads organizations, issues, and a project with its events, issues, releases, environments, stats, tags, files, user feedback, ownership, rules and replays; creates releases, deploys and comments, uploads debug files and source maps, and updates issues and releases. No DELETE, org or project settings, members, API tokens, and neither reads nor writes of client keys (DSNs) or service hooks.
- **vercel**: bearer. Reads deployments, their events, projects, the user and teams, and cancels a deployment. No creating deployments or uploading their files (a deployment runs code with the project's secrets), no environment variables (not even reading them, as they hold secrets), DELETE, tokens, webhooks, domains or project settings.
- **cloudflare**: bearer (API token). Reads everything under `/client/v4`; purges a zone's cache and writes KV values. No Worker script uploads or Pages deployments (deployed code can read the account's bindings and secrets), DNS changes, zone settings, DELETE, members, tokens or Worker secrets. The token's own permissions still apply.
- **supabase**: `apikey` (the project's secret or service-role key). It has no host, so the grant names the project (`PROJECT.supabase.co`). Reads, inserts and updates rows through PostgREST (`/rest/v1/TABLE`, GET, POST, PATCH; the rules spell out every table name but `rpc`, as `[^r]*`, `r[^p]*`, `rp[^c]*` and so on, since the proxy has no deny rules), reads and uploads storage objects, and invokes Edge Functions. No DELETE, database functions (`/rest/v1/rpc/…`, which run any SQL a function holds), Auth admin (`/auth/v1/admin`), bucket management or the Management API. A secret key bypasses row-level security, so these rules are the main limit; the client sends the same key as `Authorization: Bearer` too, so a grant on `Authorization` as well needs a second grant.
- **resend**: bearer. Sends single and batch emails, updates and cancels scheduled ones, and reads emails, domains, audiences, contacts and broadcasts. No API keys, adding or deleting domains, webhooks or DELETE.
- **twilio**: Basic, the Account SID as the user and the placeholder as the password (as the SDKs send it); the variable is `TWILIO_AUTH_TOKEN`. Sends messages and starts calls, and reads messages, calls, phone numbers and usage. No API or signing keys, buying phone numbers, subaccounts, account changes or DELETE.
- **datadog**: `DD-API-KEY`. Submits metrics, distribution points, events and check runs, and validates the key; nothing else, so no API or application keys, users, monitors or dashboards. Calls that need `DD-APPLICATION-KEY` aren't covered: grant that key separately with your own rules. For another Datadog site, name it with `--host` (`api.datadoghq.eu`).
- **pagerduty**: `Authorization: Token token=…` (the placeholder inside the value is swapped). Reads incidents, log entries, on-calls, schedules, escalation policies, users, teams, priorities and abilities; creates incidents, notes and snoozes, and updates incidents (acknowledge, resolve, reassign). No services at all, not even reads, because a service read can include its integrations' routing keys (`include[]=integrations`), which let anyone page; no extensions, webhooks, changes to users or escalation policies, or DELETE.
- **jira**: Basic, the account email as the user and the API token as the password. It has no host, so the grant names the site (`SITE.atlassian.net`). Reads `/rest/api/2`, `/rest/api/3` and `/rest/agile/1.0`; creates issues, comments, worklogs, links and transitions, searches, and edits and assigns issues. No DELETE, users, groups, projects, webhooks or permissions.
- **gitlab**: `PRIVATE-TOKEN`, on `gitlab.com` (name a self-managed host with `--host`). Reads the user, projects, groups and a project's issues, merge requests, repository, pipelines, jobs, releases, labels and milestones; opens and edits issues and merge requests and comments on them. No CI/CD variables, hooks, members, deploy keys, access tokens, project settings, merges or DELETE. Name projects by numeric ID: a path ID such as `group%2Fproj` holds an encoded slash, which no rule segment matches.
- **npm**: bearer, on `registry.npmjs.org`. Reads packages and tarballs (installs from private packages); no publishing, unpublishing, dist-tags, tokens or org membership. `registry.npmjs.org` is on the built-in allowlist, so installs without a grant still work.
- **dockerhub**: Basic (Docker Hub user and access token) to `auth.docker.io`, `GET /token` only: the registry token exchange that `docker pull` does. The pull token it returns goes to `registry-1.docker.io`, where it carries no placeholder. No login to Hub's API (`hub.docker.com`), so no repository settings, webhooks or deletes. A token with push scope can still be asked for push access: give it a read-only access token.
- **huggingface**: bearer, on `huggingface.co`. GET and HEAD only: model, dataset and Space info and downloading files. No creating, committing to or deleting repos, settings or webhooks.
- **replicate**: bearer. Creates and cancels predictions, through a model, version or deployment, and reads predictions, models, deployments, collections, trainings, hardware and the account. No creating models or deployments, trainings, the webhook signing secret or DELETE.
- **elevenlabs**: `xi-api-key`. Text to speech, speech to speech, speech to text and sound effects (POST), and reads voices, models, the user, the subscription and history. No adding or deleting voices, workspace invites or DELETE.
- **tavily**: bearer. Search, extract, crawl and map (POST), and reads usage; nothing else.
- **exa**: `x-api-key`. Search, contents, find similar, answer, chat completions and starting research tasks (POST), and reading research tasks; no Websets, API keys or DELETE.
- **gcp**: broker-minted bearer access token from a `gcp:` source. Explicit host required; cloud IAM and grant rules determine access. See Signing sources below.
- **azure**: broker-minted bearer access token from an `azure:` source. Explicit host required; service-principal permissions and grant rules determine access. See Signing sources below.
- **github-app**: broker-minted bearer installation token from a `github-app:` source. Explicit API/git host required; installation permissions and grant rules determine access. See Signing sources below.

`tests/smoke/29-preset-refusals.sh` holds, per preset, its host, where the key goes, a few calls that must be swapped and at least three that must be refused: admin keys, deletes, payouts, webhook endpoints, collaborators and members. It grants each preset (on `httpbin.org`, the stand-in upstream), sends every call through the proxy and expects the swapped ones in the audit log and `credential_outside_rules` for the rest. It also fails when `vp providers` lists a preset the table doesn't, or one not described here, so a new preset or a widened rule fails the gate until its refusals are written.

Signing presets appear in that host/placement table but use `tests/smoke/40-signing.sh` for their calls and refusals, because they require broker credential JSON and signed token exchanges rather than a static dummy key. Like AWS IAM, their provider permissions remain the primary capability limit; an owner can further restrict methods and paths on each grant.

### Presets from an OpenAPI document (src/openapi.rs)

`vp preset from-openapi FILE|https://URL [--name NAME] [--var VAR] [--host HOST] [--allow GROUP]... [--save]` reads an OpenAPI 3 or Swagger 2.0 document and prints a preset, one `KEY VALUE` line each:

```
preset sentry
host us.sentry.io
header Authorization
var SENTRY_API_KEY
docs https://…
rule releases GET,HEAD /api/0/organizations/*/releases,…
pick releases POST /api/0/organizations/*/releases,…
pick projects/delete DELETE /api/0/projects/*/*
pick projects/admin POST /api/0/projects/*/*/keys,…
```

- The host comes from the first server (its variables at their defaults; Swagger 2.0: `host` and `basePath`), and must be https. A server on a loopback, private, link-local or tailnet address, a single-label name, `localhost` or a `.local`/`.internal`/`.home.arpa` name, or a number that isn't a public IPv4 address is refused unless `--host` names the host, so a document can't point a grant at the broker's own network. `--host` replaces the server's host. The header comes from the security scheme the document requires first: an `apiKey` in a header gives its name; any other kind (bearer, Basic, OAuth) gives `Authorization`. A key sent in the query or a cookie is refused, as VP swaps headers only.
- Operations are grouped by their first tag, else by the first literal path segment that isn't a version (`v1`, `2010-04-01`, `api`). An operation whose tag or literal segments hold an administrative word (any word holding key, token or secret, such as `apitokens`; hooks and webhooks, variables and env, members, collaborators, invitations, roles, permissions, billing, SSO, SCIM, SAML, OAuth, credentials, audit, payouts, transfers, refunds, protection) goes to `GROUP/admin`; other DELETEs to `GROUP/delete`.
- Reads (GET and HEAD) of ordinary groups are `rule` lines: allowed. Writes, deletes and admin groups are `pick` lines: listed, not allowed. `--allow GROUP` turns a group's lines into rules; an unknown group is refused with the list.
- The proxy has no deny rules, so an allowed path that could also match a listed one (`/user/{account_id}` as `/user/?*` matches `/user/keys`) is left out of its rule: `overlaps` checks whether the two patterns, segment by segment, can match one path. Those paths go to a `pick GROUP/overlap` line and the command says so; edit the file to allow one.
- A path template segment (`{id}`) becomes `?*`, one non-empty segment; inside a segment (`{id}.json`) it becomes `*`. A path VP can't match exactly (dot segments, an empty segment, characters outside a plain path) is left out, and the command says which.
- `--save` writes the preset to `$VP_STATE/presets/NAME` (owner-only), and `vp providers` and `vp grant --provider NAME` read it from there, as for a built-in one (marked `(saved)`). `vp preset rm NAME` removes it; grants already made keep their rules. A saved file is checked again whenever it is read: its name, host, header, variable and paths pass the same checks as `vp grant`'s flags, and a preset with no `rule` line is refused. A saved preset can't take a built-in name. Edit the file to turn a `pick` line into a `rule` line by hand.

The document is untrusted: a stranger can publish one for an API you use. So the command runs on the broker only (`vp-machine` has no `preset` command), reads at most 64 MiB (URLs through `curl` over https only, redirects too, 120 s), refuses JSON nested deeper than 512 levels and more than 20,000 operations, and everything it takes from the document passes the checks above before it reaches a grant or the proxy's config. The fuzz target `openapi` (fuzz/README.md) feeds it documents and checks that no allowed path, as the proxy matches it, takes a listed path with its templates filled in, or any write or administrative operation of the document.

**YAML.** `vp` reads JSON only and refuses YAML with a hint: convert it outside VP first (`yq -o=json . spec.yaml > spec.json`). VP depends on rustls alone, and a YAML parser in-tree is a second large parser of untrusted input (anchors, aliases, tags) for a one-time conversion. Most providers publish JSON too (GitHub, Stripe, Sentry, Twilio).

## Tailscale (src/tailscale.rs)

`vp machine import [--tag TAG] [--name NODE]... [--prune] [--yes] [--dry-run] [FILE | -]` registers machines from `tailscale status --json` (from FILE, from stdin with `-`, or by running the CLI named by `VP_TAILSCALE`, default `tailscale`).

It reads ipnstate.Status (tailscale/ipn/ipnstate): `Self` and every value of `Peer` (keyed by node key) are PeerStatus objects with `HostName`, `DNSName`, `Tags` and `TailscaleIPs`. Nodes without a Tailscale IP are ignored.

A node's machine name is the first label of `DNSName` (the MagicDNS name, unique in the tailnet and renamable by the admin), else `HostName` (the OS hostname, not unique), lowercased with other characters turned into `-`; clashes get `-2`, `-3`, and so on. Nodes are named Self first, then peers in the order tailscale gives them (sorted by node key), and every node is named, selected or not, so a node's name doesn't change when another one starts matching.

Only peers with the machine tag (`--tag`, else `VP_IMPORT_TAG`, else `tag:agent`) and peers named with `--name` are imported; an empty tag imports only named peers. `Self` is the broker and is never imported.

A registered machine that is now an unselected node (by name or by a shared IP) is never dropped silently: without `--prune` it stays registered, its grants keep working, and a warning says so; `--prune` removes it the same way `vp machine rm` does (`forget_removed_machine`: grants revoked, removal recorded, install record, leave deadline and asks dropped), so a node imported later under that name inherits nothing.

New machines can be granted secrets once registered, and anyone holding an auth key with the tag shows up in the tailnet, so the owner confirms each batch: new machines are listed and added only once confirmed, at a prompt on the controlling terminal (`/dev/tty`, because stdin may be the status JSON) or with `--yes`. Without either, nothing new is added and the command fails with the list. IP updates of machines already registered apply without asking, and are printed. Each new machine gets its own one-time enrollment code, as with `vp machine add`.

Exit status 127 from the tailscale command is reported as "command not found", because a wrapper such as `tests/fakes/fake-tailscale` exits 127 when it finds no `tailscale`.

The owner page uses the same rules: its Add machine list shows peers with the machine tag (never the broker) that aren't registered yet, and its Add button registers one as `vp machine import --yes` would and returns its one-time enrollment code (the caller holds the store lock). The broker's own tailnet addresses (`Self`) are used for the install command when `--listen` binds every address.

## The broker's machine endpoint (src/endpoint.rs)

`vp serve --listen` serves what `vp run`, `vp list` and `vp enroll` on a machine ask for (their client half is `crates/vp-machine/src/run.rs`), the catalog (`GET /v1/catalog`, `catalog.rs`), and the machine installer with its builds.

Environment: `VP_DIST` is the directory of machine client builds served by `/v1/vp?build=`, with their `SHA256SUMS` (default `dist` next to the `vp` binary; `install/build-dist.sh` makes them).

Refusals: a request that asks for JSON (`Accept: application/json`, as `vp` does) gets refusals as `Refusal` JSON; others get the plain message. `/v1/install` is piped into `sh` (`curl …/v1/install | sh`), so a refusal there is a script too: it prints the message on stderr and exits 1.

**Setup files** (`/v1/install`, `/v1/vp`, `/v1/ca.crt`): what a registered machine needs to set itself up, all public: the installer (`install/machine.sh`, pointed at the address the caller used, with the builds' checksums), the `vp` build for its OS and architecture (`?build=linux-x86_64`, a file in `VP_DIST`), and the proxy's CA certificate. The caller shows its enrollment code or its token (an upgrade), which the installer carries on to fetch the rest and enroll. Unregistered callers get the command that registers them. Because the credential has already been checked to be this machine's code or token, only those characters (alphanumerics and `_`) are put into the script. The installer embeds the `Host` header, so only an address or a DNS name is accepted there. Only builds listed in `SHA256SUMS` are served, so `build` can never name another file.

`installs.tsv` records when each machine first fetched the installer, one `NAME\tUNIX_SECONDS` row each, for the owner page; `vp machine rm` drops the machine's row.

**Enrollment** (`POST /v1/enroll` with `Authorization: Bearer CODE`): a machine's one-time code, presented from one of its addresses and within its hour, becomes a new token for that machine. The broker keeps only the token's hash, and the code stops working. The code is checked again under the state lock, so two requests can't both spend one code. If reloading the proxy fails afterwards, `vp serve` reloads on its next tick; the token is already saved.

**Environment** (`GET /v1/env?release=VAR,VAR&want=VAR,VAR`): the caller machine's active grants, one `VAR\tMODE\tHEX(value)` line each, after a `machine\tNAME` line. Real passthrough values (read from the secret's source) are released only for variables listed in `release`, and never without their audit record: the `released` row is appended first, under the state lock so a backup never reads half a row, and if it can't be recorded the value is refused. The source is read before that lock is taken, so under the lock the broker checks again that the grant is still active and the machine's token unchanged; a grant revoked or replaced, or a machine removed or re-enrolled, while the value was being read is refused with a 409 and no `released` row. A request with a `vpr_` run session credential is refused with a 403 when `release` names any variable; `run=ID` with a machine token attributes the `released` rows to that run and is refused with a 401 unless it names an active session of that machine token. With `VP_UI_URL` set, each `want` variable the machine has no active grant for gets a `missing\tVAR\tSECRET\tLINK` line, with the secret it was last granted from (on any machine; empty when no grant ever named it) and the owner page link for that grant.

## Health notifications (src/health.rs)

`health.rs` supplies the same health snapshot to the authenticated owner API and a separate `vp serve` monitor, with or without `--ui`. `vp ask notify URL` or `vp ask notify --slack URL` enables both access-request and health notifications. Proxy config refusal or unreachability, each configured store outage, each OAuth renewal failure and stale, failed or never-completed configured backups send one failure notification and one recovery. A stale backup becoming a failed backup is still the same incident. Disabled backups and successful local-only backups are not failures. Removing a store or connection stops monitoring it without claiming recovery.

The monitor does not block expiry or renewals. It tells the owner about a transition only once the channel accepted the message (a 2xx), and sends in order from the monitor's own thread, so a recovery never overtakes its failure alert. A refused or timed-out message is logged and tried again at the next sample while the condition still differs from what the owner was last told; after one failed send, the rest of that sample waits, so an unreachable channel costs one 10-second attempt per sample. A condition that clears before its alert was ever delivered sends nothing. What the owner has been told is kept in `$VP_STATE/health-told` (mode 0600: a digest of the channel and the keys of the alerted conditions), so a restart neither repeats an alert nor loses the recovery of a condition that cleared while the broker was down. A different channel (`vp ask notify` with another URL) starts afresh: it hears every condition that is failing now and has no recovery for one it never heard fail. Disabling notifications clears the file. Messages contain fixed condition labels, not raw provider or store errors, paths, tokens, webhook URLs or callback addresses. OAuth messages identify connections by the first twelve hex digits of SHA-256 of the connection name; detailed names and errors remain on the authenticated owner page. The existing machine diagnostic still prints one line saying the broker is unreachable and what to check.

## Owner page stylesheet (src/ui/app.css)

The stylesheet is laid out in sections, in order: base and variables, header and tabs, controls, marks (status dots and chips), lists, the grant sheet (side panel), and the phone layout (`max-width: 720px`).

## `vp try` (src/trial.rs)

`vp try` is a first run without a second computer or a tailnet. It still needs a password manager, connected with the install line's `--store`. The broker is installed on the same computer with `--network local` (install/broker.sh), which binds and announces 127.0.0.1 only and runs the proxy and `vp serve` as the `vp` user, as on any broker. `vp try` then runs as the person (the user their agents run as), never as `vp` or root: the installed `/usr/local/bin/vp` passes `try` through without `sudo -u vp`, and every broker command `vp try` runs goes back through that wrapper as `vp`.

What it does, in order:

1. Checks that the broker is on this computer (`VP_BROKER` on loopback), that it isn't running as root, that `/var/lib/vp` (the path the wrapper uses; `VP_STATE` doesn't change it) exists and can't be read by the caller, and that `/etc/vp/ca.crt` is there. A state the caller can read means its agents could read the keys, so it stops before saving anything.
2. Takes the key's password manager reference, `[NAME=]SCHEME:REF` (`NAME=` names the secret; the default is `anthropic`). `file:` and `env:` are refused, and so is no reference at all.
3. Looks NAME up with `vp providers` as `vp`, so built-in and saved presets both count. A preset gives the grant its variable, header and rules; `--host` then only changes the host (`--provider NAME --host HOST`). A name that isn't a preset needs `--host`, and gets any method on any path there.
4. Refuses a secret NAME that already exists with another reference, so it never re-points a key the owner set up. Refuses a machine name (the short hostname, or `--machine`) that is already registered unless this computer's own token belongs to it, so it never widens or takes over a machine the owner added.
5. Runs `vp secret add NAME REF`, adds the machine with `any`, grants, and only then issues the enrollment code and enrolls, so the caller's `~/.config/vp/token` changes last. If any step fails, it removes the secret and machine it added. The sudo ticket is dropped (`sudo -k`) whether it succeeded or not.
6. Prints why this is weaker than a real broker, a warning when the caller has sudo without a password (then the user boundary protects nothing), the `vp run` line, and `vp try move USER@BROKER`. The last line is `vp-try: ok machine=… secret=… broker=… warnings=…`, the shape of the installer's `vp-setup:` line.

`vp try move USER@HOST` moves the whole state to a real Linux broker already installed on HOST (tailnet or private address; a `--no-tailnet` broker's TLS certificate isn't re-issued yet, so it refuses). It prints the broker it found and the address it will bind this machine to, and asks before anything is read with sudo or uploaded (`--yes` skips the question). The sudo ticket is dropped on every exit. Then it stops this computer's broker (`vp`, `vp-proxy` and the backup and update timers) and moves `/var/lib/vp` to `/var/lib/vp.moving` under the state lock, so the backup is the last state: an owner command run during the move fails instead of changing a state the move would then discard, and agents here have no proxy until the move ends. A root `sh` started with sudo holds it there and puts it back and starts the broker again when the move fails, is interrupted (HUP, INT, TERM) or `vp` itself dies; only after the remote broker answers does it remove it. Over one ssh connection it copies that encrypted backup and the backup key (`--key FILE`, a file holding the key the install printed; a broker from before post-quantum backups falls back to `/etc/vp/backup.key`) into a 0700 temp directory there; that directory is removed when the restore ends, and a detached `sleep 900; rm -rf` removes it even if ssh drops first. The restore runs with `sudo`: `vp restore --force`, then:
- the machine is rebound from `any` to the address the new broker sees this computer at (read from its refusal of a request without a token, made before the upload; behind NAT that is the outside address), so its token works only from there. If the token then doesn't answer, it stops before touching this computer and says that the remote holds the restored state and how to rebind the machine there;
- the restored state encrypts backups to the moved public key, so the key the person already saved keeps opening them; an old PEM key is kept as `/etc/vp/backup.key.from-try` (root 0400) for the person to save and delete;
- the proxy CA key, the owner page token and the management token are made new, since the old ones lived on a computer agents ran on.

An interruption during the remote restore (an ssh drop, HUP, INT or TERM) or a failure in it puts the remote's earlier state back from the `/var/lib/vp.pre-restore-*` aside and starts its broker again. The remote refuses when it already has secrets or machines, unless `--force` (they are kept aside, as any restore does). Only once the remote broker answers this computer's machine token does it remove the local broker: units, `/var/lib/vp`, `/etc/vp`, the binaries and the `vp` user. A removal that leaves any of those behind is reported as failed, not ok. An interruption during the removal itself leaves this computer's broker stopped and partly removed, and `vp try move` can't be run again from there (it needs the local broker answering): finish the removal by hand and install the remote's machine client. Then it pipes the remote's `/v1/install` into `sh`, so this computer becomes one of its machines with the same token, grants and placeholders, and the new CA.

**Is a separate OS user enough?** It protects the password manager credential in `/etc/vp/broker.env` from programs running as the person, which is what agents are. It doesn't protect it from root, from anything with the person's sudo (with a password cached, or none), or from a kernel or service exploit. On Linux the broker installer needs sudo once, to create the `vp` user and the systemd units; without root there is no second user, so `vp try` needs a person who can run sudo, and refuses a state the caller can read. On macOS the installer's hidden `_vp` user (alias `vp`) plays the same part under launchd; admin users there have sudo with a password by default, and the same warning applies when it is passwordless. `tests/smoke/36-try.sh` checks the refusals; `tests/vm/try-vm.sh` (`VP_TRY_VM=1`) runs the whole path on fresh boxd VMs, including another OS user on the same computer getting nothing.

## Signing sources

`gcp:SOURCE`, `azure:SOURCE` and `github-app:SOURCE` wrap an existing broker-only source containing a JSON credential. `SOURCE` is a store reference, including a field whose value is the complete JSON object. For example, `vp secret add cloud gcp:vault:secret/service-account` reads the complete Vault object, while `gcp:op:op://vault/item/credential` reads the JSON stored in that 1Password field. Use the matching provider preset and name the API host: `vp grant cloud --provider gcp --machine worker --host storage.googleapis.com`. Rules, TLS/port restrictions, expiry and budgets work as for ordinary header grants. Signing credentials cannot be granted in passthrough or SigV4 mode, including by replacing a secret that already has such a grant. Store migrations preserve the signing wrapper and the machine's placeholder.

Signing setup is CLI-only: the owner page accepts ordinary connected-store references, not signing wrappers or broker credential JSON. All three signing presets require an explicit `--host` and are omitted from the page's preset picker. GitHub API grants use `--host api.github.com`; git HTTPS grants use `--host github.com`. Existing signing grants remain ordinary visible/revocable grants.

Broker credential formats:

- **GCP:** the standard `service_account` JSON key, with `client_email`, `private_key`, and optionally `private_key_id`, plus a nonempty `scopes` array, for example `["https://www.googleapis.com/auth/cloud-platform"]`. `token_uri`, when present, must be `https://oauth2.googleapis.com/token` or `https://accounts.google.com/o/oauth2/token`. The broker signs a service-account JWT, exchanges it at Google's token endpoint and holds the access token in memory.
- **Azure:** string fields `tenant_id`, `client_id`, `client_secret`, and `scope`, for example `https://management.azure.com/.default`. The broker uses the tenant's client-credentials v2 token endpoint. Tenant identifiers are a UUID or tenant domain, not a URL or path.
- **GitHub App:** string fields `app_id` (the app ID or client ID), `installation_id`, and `private_key` (an RSA PEM, PKCS#1 or PKCS#8, at least 2048 bits). The broker signs a short-lived app JWT and obtains the installation token, valid for at most one hour. Installation permissions remain those granted to the app. Grant `api.github.com` for API calls and separately `github.com` for git HTTPS.

The presets select `CLOUDSDK_AUTH_ACCESS_TOKEN`, `AZURE_ACCESS_TOKEN` and `GH_TOKEN`, respectively. Under `vp run`, these contain only opaque placeholders. Clients must use a supported token override or helper; do not put service-account JSON, service-principal secrets, app keys or signed assertions on the machine:

- `gcloud storage buckets list --project PROJECT` reads `CLOUDSDK_AUTH_ACCESS_TOKEN`. Google SDKs can use `google.oauth2.credentials.Credentials(token=os.environ["CLOUDSDK_AUTH_ACCESS_TOKEN"])` with their normal authenticated transport.
- `az rest --url URL --headers "Authorization=Bearer $AZURE_ACCESS_TOKEN"` uses the explicit header without logging in. Azure SDKs accept a `TokenCredential` that returns an `AccessToken` containing the placeholder; their bearer policy still sends the request through the proxy. `AZURE_ACCESS_TOKEN` is the VP grant's variable, not a built-in Azure CLI login mechanism. Other `az` commands are not claimed to consume it automatically.
- `gh api installation/repositories` and Octokit use `GH_TOKEN` as their token override. For git, use an ordinary credential helper returning `username=x-access-token` and the placeholder as `password`, or an `Authorization: Basic` extra header containing that pair. Set `git -c http.proxyAuthMethod=basic ...` so libcurl authenticates the CONNECT with `vp run`'s proxy URL before sending the placeholder; otherwise git may send an anonymous CONNECT, which cannot carry an approved machine credential.

`iron-proxy/patches/0021-signing-source.patch` implements the token source. It never sends private-key JSON through the replacement transform: only the minted token is returned to that transform, with normal response swap-back enabled. Renewal is serialized and occurs with a quarter of the token's life left (at most 60 seconds). An issuer outage is a 503 `credential_store_unavailable`; no expired-token fallback is used. A mint runs detached from the request that triggered it, so a client that gives up cannot abort it or fail the clients waiting behind it, and a failed mint refuses further attempts for one second counted from when it failed, so clients queued behind a slow issuer fail together instead of each repeating the full wait. The cache belongs to one grant in one policy generation: every policy reload discards it and the next request mints again. Broker-only endpoint overrides and redaction boundaries are described in `iron-proxy/README.md`. `tests/smoke/40-signing.sh` runs the official clients against isolated stand-ins, validates JWT signatures and OAuth forms, and checks renewal, refusal, recovery and confinement without a cloud account or live GitHub connection.
