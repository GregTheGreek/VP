# VP, Executor and Tailscale Aperture

Three ways to let agents use credentials they shouldn't hold. One table per topic. What VP defends and what it doesn't is in [threat-model.md](threat-model.md).

**How this was checked.** Every claim about another product cites a source in [Sources](#sources), all read on **2026-11-24**:

- Executor: its source at commit [`45e39ee`][E-commit] (still the head of its `v2` branch that day) and its docs on executor.sh.
- Tailscale Aperture: its docs on tailscale.com.
- VP: this repository; the links go to the README that describes each point.

A cell marked *(inference)* is our reading, not the vendor's words. "Not stated" means the sources listed don't say; it doesn't mean the product lacks it. When a vendor changes, so may these tables; re-check before quoting them.

In short: Executor is a tool platform. It holds your credentials and gives agents tools over MCP. Aperture is an LLM gateway plus a tailnet agent. It holds provider keys and gives agents models and connectors. VP is a network broker. It leaves keys in your password manager and swaps them into whatever HTTPS the agent's programs send.

## Where the secret is

| | VP | Executor | Aperture |
| --- | --- | --- | --- |
| Where the real key is kept | In your password manager (1Password, Bitwarden Secrets Manager, HashiCorp Vault or OpenBao, AWS Secrets Manager). The broker keeps only a reference to each, and the proxy holds the value in memory once read. [crates/vp/README.md](../crates/vp/README.md#what-vp-is) | In Executor's own database. Account fields are encrypted with AES-GCM. [E-local] | In the gateway's JSON configuration, in each provider's `apikey` field. "API keys stay in the server configuration, never on developer devices." [A-what] [A-config] |
| What unlocks it | The store's own credentials in `/etc/vp/broker.env`, readable only by root on the broker. [install/README.md](../install/README.md#agents-on-the-same-machine-as-the-broker) | Local: an encryption key in the OS credential store, or in `keys.json` in the data directory when there is no store; "Anyone who can read `keys.json` can use the local API and decrypt saved accounts." [E-local] Self-host: a generated `encryption.key` under `/app/data`. [E-selfhost] Cloud: one `EXECUTOR_ENCRYPTION_KEY` from the deployment's environment. [E-cloud] | Not stated. |
| External password managers | The four above. 1Password and Bitwarden Secrets Manager are tested against dedicated real test accounts; Bitwarden's real revocation and forced write outages remain untested. Vault and AWS Secrets Manager have local stand-in coverage only; real-service checks remain deferred. [getting-started.md](getting-started.md#limitations-and-verification-status) | None in the v2 source. Issue #2274, asking for 1Password as a credential provider, is open with no replies. [E-2274] | Not stated. The documented `apikey` field takes the key itself. [A-config] |
| Where that machine is | A broker of its own, apart from the machines agents run on. | Local mode: the machine that runs Executor, usually the one the agent runs on *(inference)*. Self-host and Cloud: a server. [E-docs] | The gateway, in your tailnet. [A-what] |

## The stand-in and the swap

| | VP | Executor | Aperture |
| --- | --- | --- | --- |
| What the agent's side holds | A placeholder per grant and machine (`ph_` and 96 random bits) in the variable the program reads. [crates/vp/README.md](../crates/vp/README.md#placeholders) | App code gets a sealed handle (`exsec_…`) when the provider declares hosts; otherwise the real value. [E-handles] Apps built on app protocol 6 or earlier "read every credential field as a real value", and those protocols are still supported. [E-protocols] The agent itself calls tools and "never sees the credential". [E-docs] | Nothing, or a dummy key some clients require (Claude Code: `apiKeyHelper` returning `-`). [A-what] [A-claude] |
| Where the swap happens | iron-proxy on the broker. The client keeps its usual API URL; the proxy opens TLS and swaps the placeholder. [iron-proxy/README.md](../iron-proxy/README.md) | The app's outbound network, outside app code, opens the handle. [E-handles] | The gateway, a reverse proxy. Clients point their base URL at it, such as `ANTHROPIC_BASE_URL`. [A-what] [A-claude] |
| Where the real value may go | Only in the grant's one header, only to its exact host and port, over TLS, for its methods and paths. Never into the body, path or query. [crates/vp/README.md](../crates/vp/README.md#hosts-ports-and-tls) | Only to the provider's declared hosts. A method with placements narrows it to matching headers or query parameters over HTTPS; without placements it is substituted "anywhere in the request". [E-handles] | To the provider's `baseurl`, in the header type the provider's `authorization` names. [A-config] |
| An upstream that echoes the key | Swapped back in headers, trailers and bodies, also URL-, JSON-, base64-, hex-, `\u`- and percent-encoded, in gzip, deflate and streamed bodies; other encodings refused (502). A transformed echo gets through. [iron-proxy/README.md](../iron-proxy/README.md#swapping-back-in-responses-0014) | Swapped back in headers and complete JSON, form and text bodies up to 1 MiB. "A streamed, binary or oversized body, or a value the service transformed, reaches app code as sent." A request carrying a handle is never sent with `TRACE`. [E-handles] | Not stated. |

## Access control

| | VP | Executor | Aperture |
| --- | --- | --- | --- |
| Who is identified | A machine: its tailnet address and its own machine token, both checked on every request. Programs on one machine are not told apart. [crates/vp/README.md](../crates/vp/README.md#machines-and-enrollment) | People (accounts, organizations) and each MCP client's grant, which covers all apps or chosen ones. [E-grant] | The user, through Tailscale identity; "Users do not log in to Aperture separately or hold API keys." [A-what] |
| Default | Nothing: a machine gets a key only after the owner grants it. | When an agent connects, consent defaults to "All apps" ("Every app you can use, including apps you add later.") and "Automatic" approvals ("Executor does not ask. Your agent's own permission prompts decide."). [E-consent] | Deny by default: "without a matching grant, a user cannot access any models." [A-config] |
| What a rule names | A secret, a machine, a host and port, methods, paths and an optional expiry. Revoking takes effect at once. [crates/vp/README.md](../crates/vp/README.md#grants) | Which apps a connection reaches. Approvals are declared per tool in the app's code ("nothing is inferred"). [E-grant] [E-approvals] | Models (by glob), roles and quotas, using Tailscale grants; connectors by label. [A-config] [A-connectors] |
| Asking a person per request | Only for refused requests: a request outside every grant (`not_granted`, `credential_outside_rules`) becomes an ask the owner approves or declines from a phone, optionally notified through a webhook such as ntfy; an approval is a placeholder grant that expires (1 hour by default). Requests a grant allows are never held. [crates/vp/README.md](../crates/vp/README.md#asks-srcaskrs) | Per tool: always, never, or a function of the input. [E-approvals] | Guardrails and hooks can inspect, modify or block requests. [A-what] |
| Record of use | Every swap, refusal and out-of-rules request, by grant and machine (`vp audit`). [crates/vp/README.md](../crates/vp/README.md#audit-log-srcauditrs) | Hosted and self-host: a tool call log kept 30 days. [E-log] | User, model and token counts per request, and full request and response capture. [A-what] |

## Coverage

| | VP | Executor | Aperture |
| --- | --- | --- | --- |
| What traffic is covered | Any HTTP(S) from programs started under `vp run` or `vp up` that honour proxy settings: Claude Code, Codex, `gh`, `curl`, SDKs, scripts. [README.md](../README.md) | Calls made by Executor apps, which agents use as tools through one MCP endpoint. [E-docs] | LLM requests from clients set up to use the gateway, in the API formats it supports. MCP servers and HTTP APIs through connectors. [A-providers] [A-connectors] |
| What the client needs | Run it as `vp run -- <command>`; VP sets the proxy and CA variables. [getting-started.md](getting-started.md) | An MCP client pointed at Executor's endpoint. [E-docs] | Each client configured with the gateway URL; "Client-side Aperture gateway URLs and provider-side `baseurl` values are different settings." [A-providers] [A-claude] |
| Programs that ignore the setup | They go direct with only a placeholder, so they fail. With network lockdown they fail closed. [tests/README.md](../tests/README.md#pain-log) | Not covered: a call made outside an app never gets a credential from Executor *(inference)*. | Not covered: a client that isn't pointed at the gateway talks to the provider with whatever key it has *(inference)*. |
| Subscription logins (Claude Pro or Max, ChatGPT) | Through VP: Claude Code with a `claude setup-token` token granted like a key, Codex with a ChatGPT plan signed in on the broker. [install/README.md](../install/README.md#claude-code) | Not stated. | Through passthrough mode, which forwards the client's own credential. [A-config] |

## Failure cases

| What goes wrong | VP | Executor | Aperture |
| --- | --- | --- | --- |
| An agent's machine is taken over | It holds placeholders that work only from that machine, with its token, within its grants. Passthrough grants' values are exposed. [threat-model.md](threat-model.md) | Local mode: whoever can read `keys.json` "can use the local API and decrypt saved accounts". [E-local] | No provider key on the device. [A-what] |
| The server holding the keys is taken over | Root on the broker has every key. [threat-model.md](threat-model.md#what-vp-does-not-defend-and-why) | Self-host: the data volume holds both the database and `encryption.key`. [E-selfhost] | The configuration holds the keys. [A-config] |
| An upstream returns the key transformed | It reaches the machine. [iron-proxy/README.md](../iron-proxy/README.md#swapping-back-in-responses-0014) | It reaches app code; "the declared hosts remain the trust boundary". [E-handles] | Not stated. |
| An app or client is older than the protection | — | Apps on protocol 6 or earlier read real values. [E-protocols] | — |
| The key store is unavailable | Requests that need the key get 503 `credential_store_unavailable`; nothing goes out with the bare placeholder. [iron-proxy/README.md](../iron-proxy/README.md) | Local: when the OS store is denied or locked, or `keys.json` is missing, startup stops. [E-local] | Not stated. |
| The broker or gateway is down | Every request that needs a key fails until it's back. [getting-started.md](getting-started.md#limitations-and-verification-status) | Not stated. | Not stated. |

## Build it yourself

For one person with one key on one machine, building it yourself is simpler: read the key from your password manager when the program starts. VP adds a broker machine to keep running and protect, it sees the contents of every request it swaps a key into, and while it is down every request that needs a key fails. [threat-model.md](threat-model.md#what-vp-does-not-defend-and-why) What a home-built broker has to match to keep keys off agent machines as VP does:

| What it has to do | How VP does it |
| --- | --- |
| Give each machine a stand-in, not the key | One placeholder per grant and machine (`ph_` and 96 random bits), accepted only from that machine's address with its machine token. [crates/vp/README.md](../crates/vp/README.md#placeholders) |
| Swap the key into HTTPS without changing clients | iron-proxy on the broker opens TLS and swaps the placeholder in the grant's one header, only for its exact host, port, methods and paths. [iron-proxy/README.md](../iron-proxy/README.md), [crates/vp/README.md](../crates/vp/README.md#hosts-ports-and-tls) |
| Catch placeholders hidden in a request, and keys echoed back | Placeholders are found raw, percent-decoded and in base64; echoed keys are swapped back in headers, bodies and trailers in the encodings listed. [threat-model.md](threat-model.md#what-vp-defends) |
| Expire, revoke and ask | Grants can expire; revocation takes effect before `vp revoke` returns; a refused request becomes an ask the owner approves, and an approval expires. [crates/vp/README.md](../crates/vp/README.md#grants), [crates/vp/README.md](../crates/vp/README.md#asks-srcaskrs) |
| Leave keys in the password manager | 1Password, Bitwarden Secrets Manager, HashiCorp Vault or OpenBao, and AWS Secrets Manager; the broker keeps references. With the store down, requests get 503 and nothing goes out with the bare placeholder. [crates/vp/README.md](../crates/vp/README.md#secret-stores-srcstorers) |
| Refresh OAuth tokens that rotate on use | The new pair is saved to `oauth-pending` before the first store write, so a crash after the provider answers doesn't lose the only live refresh token. [crates/vp/README.md](../crates/vp/README.md#renewal-rules) |
| Authenticate machines to the broker | A tailnet address and a machine token on every request, or TLS 1.3 when there is no tailnet. [crates/vp/README.md](../crates/vp/README.md#machines-and-enrollment), [crates/vp/README.md](../crates/vp/README.md#no-tailnet---no-tailnet) |
| Keep keys out of logs and listings | The proxy logs before it swaps; a leak sweep checks logs, listings and the owner page. [threat-model.md](threat-model.md#what-vp-defends) |
| Keep checking all of it | End-to-end smoke sections against a running broker, ten fuzz targets, and a nightly run of every section on OpenBao and on HashiCorp Vault, with 10 minutes of fuzzing per target. [tests/README.md](../tests/README.md#ci), [fuzz/README.md](../fuzz/README.md) |
| Ship builds others can check | Reproducible builds and a signed manifest; anyone with the source can rebuild and compare checksums. [release/README.md](../release/README.md#publishsh-and-the-signed-manifest) |

## What each does that the others don't

- **VP**: keys stay in the password manager you already use; placeholders are bound to one machine; covers any program's HTTPS, not only LLM or tool calls.
- **Executor**: apps, tools and per-tool approvals, app schedules and webhooks, and a hosted option. [E-docs] [E-approvals] [E-accounts]
- **Aperture**: model routing, usage and cost tracking, spending limits, guardrails, and an agent that runs commands on machines you connect. [A-what]

## Sources

All read on 2026-11-24.

**Executor** (source at commit `45e39ee12500bf3396535b13168a02831ed5c106`, branch `v2`):

- [E-commit] — the commit.
- [E-docs] — "What Executor is", executor.sh/docs.
- [E-approvals] — "Tools and approvals", executor.sh/docs.
- [E-accounts] — "Providers and accounts", executor.sh/docs.
- [E-handles] — `packages/sdk/src/implementation/credential-handles.ts`, lines 1–35 and 74–75.
- [E-protocols] — `packages/sdk/src/implementation/app-protocols.ts`, lines 224–234 and 310–331.
- [E-local] — `apps/local/server/README.md`, lines 14 and 75–121.
- [E-selfhost] — `apps/hosted/self-host/README.md`, line 211.
- [E-cloud] — `apps/hosted/cloud/src/infrastructure/secrets.ts`, lines 7–34.
- [E-log] — `apps/hosted/server/src/implementation/tool-call-log.ts`, line 53; self-host builds on that server (`apps/hosted/self-host/package.json`, line 23).
- [E-consent] — `packages/ui/src/implementation/dashboard/mcp-consent.tsx`, lines 288–293 and 476–481, and the e2e test asserting those defaults, `e2e/tests/mcp-sign-in-page.spec.ts`, lines 204–222.
- [E-grant] — `packages/mcp-auth/src/contracts/grant.ts`, lines 14–22.
- [E-2274] — issue #2274, opened 2026-10-12.

**Tailscale Aperture** (tailscale.com/docs/aperture):

- [A-what] — "What is Aperture?" (page says last validated Nov 10, 2026).
- [A-config] — "Aperture configuration reference".
- [A-claude] — "Use Claude Code with Aperture" (page says last validated Sep 28, 2026).
- [A-providers] — "Supported providers and clients".
- [A-connectors] — "Connectors".

[E-commit]: https://github.com/UsefulSoftwareCo/executor/commit/45e39ee12500bf3396535b13168a02831ed5c106
[E-docs]: https://executor.sh/docs
[E-approvals]: https://executor.sh/docs/concepts/tools-and-approvals
[E-accounts]: https://executor.sh/docs/concepts/providers-and-accounts
[E-handles]: https://github.com/UsefulSoftwareCo/executor/blob/45e39ee12500bf3396535b13168a02831ed5c106/packages/sdk/src/implementation/credential-handles.ts#L1-L75
[E-protocols]: https://github.com/UsefulSoftwareCo/executor/blob/45e39ee12500bf3396535b13168a02831ed5c106/packages/sdk/src/implementation/app-protocols.ts#L224-L331
[E-local]: https://github.com/UsefulSoftwareCo/executor/blob/45e39ee12500bf3396535b13168a02831ed5c106/apps/local/server/README.md#key-storage
[E-selfhost]: https://github.com/UsefulSoftwareCo/executor/blob/45e39ee12500bf3396535b13168a02831ed5c106/apps/hosted/self-host/README.md?plain=1#L211
[E-cloud]: https://github.com/UsefulSoftwareCo/executor/blob/45e39ee12500bf3396535b13168a02831ed5c106/apps/hosted/cloud/src/infrastructure/secrets.ts#L7-L34
[E-log]: https://github.com/UsefulSoftwareCo/executor/blob/45e39ee12500bf3396535b13168a02831ed5c106/apps/hosted/server/src/implementation/tool-call-log.ts#L53
[E-consent]: https://github.com/UsefulSoftwareCo/executor/blob/45e39ee12500bf3396535b13168a02831ed5c106/e2e/tests/mcp-sign-in-page.spec.ts#L204-L222
[E-grant]: https://github.com/UsefulSoftwareCo/executor/blob/45e39ee12500bf3396535b13168a02831ed5c106/packages/mcp-auth/src/contracts/grant.ts#L14-L22
[E-2274]: https://github.com/UsefulSoftwareCo/executor/issues/2274
[A-what]: https://tailscale.com/docs/aperture/what-is-aperture
[A-config]: https://tailscale.com/docs/aperture/configuration
[A-claude]: https://tailscale.com/docs/aperture/how-to/use-claude-code
[A-providers]: https://tailscale.com/docs/aperture/reference/supported-providers-clients
[A-connectors]: https://tailscale.com/docs/aperture/connectors
