# VP (vault proxy)

**One place for your secrets. Every agent, sandbox and CI job gets only the access you grant it.**

VP (vault proxy) is an open-source, self-hosted credential broker for AI coding agents such as Claude Code and Codex, and for sandboxes, scripts and CI. Your secrets stay in your password manager. Machines get placeholders, and the broker swaps in the real value only for the requests you grant.

[Website](https://vp.gregthegreek.com) · [Documentation](https://docs.vp.gregthegreek.com) · [Compare approaches](https://docs.vp.gregthegreek.com/compare) · [Latest release](https://github.com/GregTheGreek/VP/releases/latest) · [Changelog](CHANGELOG.md)

## The problem

VP started with my own pain. Every time I tried a different personal agent (Grok, Muse, Dot, etc.) or coding agent (Amp, T3, etc.), I had to push the same secrets into yet another box, and it got extremely frustrating. Similarly, every secret I had to upload became yet another breach I wasn't in the mood to monitor or think about. I was already a user of [iron-proxy](https://github.com/paradigmxyz/iron-proxy), but I needed more flexibility than it gave me, while managing fleets of tools and agents. VP is what came out of that.

## What is VP?

Far more things need credentials than before: personal agents, developer agents, sandboxes, containers, CI jobs. Each one needs API keys, tokens or OAuth sign-ins for many services. Passing those around is clunky. You copy keys into env files, sandbox settings and CI secrets, the same key ends up in a dozen places, and every new box means doing it again.

VP stops you passing keys around at all. Your secrets stay in a single secret manager (1Password, Bitwarden Secrets Manager, HashiCorp Vault or OpenBao, or AWS Secrets Manager), not spread across every box and service that uses them. A broker you host reads them from there and hands out access on the fly, one grant at a time: this machine, this secret, these hosts, methods and paths, for this long. The machine holds only a placeholder, and the broker swaps in the real value as the request passes through. Revoking a grant ends that machine's access, and the key itself never moved. OAuth works the same way: you sign in once through the broker, and it keeps and renews the tokens ([OAuth and API-token services](docs/oauth.md)).

VP takes [iron-proxy](https://github.com/paradigmxyz/iron-proxy), an open-source egress firewall for untrusted workloads, as its base. The broker runs a pinned release with [VP's patches](iron-proxy/README.md), and VP adds the structure around it: machines, grants, secret stores, OAuth connections and an audit log. It works on laptops, containers, CI runners and cloud sandboxes ([integration kits](kits/README.md)), with any HTTP(S) tool that honours proxy settings, including Claude Code, Codex and curl.

## Install

Install it in your broker's terminal (an always-on Mac or Linux computer you own, not the one your agents run on). The line downloads the newest signed release from this repository, then opens a setup page that walks you through the rest (on Linux it prints the page's link):

```sh
curl -fsSL https://vp.gregthegreek.com/install | sh
```

Or let your coding agent guide you. Paste this prompt into Claude Code, Codex or another agent on the computer your agents run on:

```text
Onboard me to VP. Use https://docs.vp.gregthegreek.com/llms-full.txt and follow https://docs.vp.gregthegreek.com/start.md.
```

The agent tells you what to run on the broker. Do not let an agent run on the broker itself.

## How it works

1. Your secrets stay in one secret manager. The broker, a computer you own, reads them from there.
2. You grant a machine access to a secret: which hosts, methods and paths, and for how long.
3. A program on that machine holds a placeholder, never the real key. Its requests go through the broker.
4. The broker swaps in the real key only for requests the grant allows, and logs each one.

The [documentation site](https://docs.vp.gregthegreek.com) walks through installing, granting access, integrations and troubleshooting. In this repository, [Getting started](docs/getting-started.md) covers the same ground in more depth, and [docs/](docs/README.md) lists every guide.

## Know the boundary

The broker reads real keys and decrypts proxied traffic. A grant permits every request within its rules; VP does not prevent misuse of allowed access or other data leaving. Passthrough grants expose real values. Read the [threat model and limits](docs/threat-model.md) before using real credentials. Your own Claude subscription works for Claude Code, and a ChatGPT plan for Codex.

## Repository map

Working on VP? Start with [CONTRIBUTING.md](CONTRIBUTING.md) and [AGENTS.md](AGENTS.md). The code and the README beside it are the documentation.

| Folder | Holds | Explained in |
| --- | --- | --- |
| `crates/` | the Rust workspace: `vp`, the broker's CLI and server, and `vp-machine`, the client every other machine runs | [crates/README.md](crates/README.md) |
| `iron-proxy/` | the pinned upstream proxy and VP's patches to it | [iron-proxy/README.md](iron-proxy/README.md) |
| `fuzz/` | the cargo-fuzz targets over VP's parsers, renderers and checks | [fuzz/README.md](fuzz/README.md) |
| `tests/` | the end-to-end test bed: smoke sections, fakes, VMs, installer and soak checks, lints | [tests/README.md](tests/README.md), and the READMEs in [fakes/](tests/fakes/README.md), [vm/](tests/vm/README.md) and [installer/](tests/installer/README.md) |
| `release/` | the scripts that tag a release and sign its manifest | [release/README.md](release/README.md) |
| `install/` | the install line, the broker and machine installers, the updater and the release builds | [install/README.md](install/README.md) |
| `kits/` | one-command setups for Claude Code, Codex, Cursor, containers, CI, sandboxes and MCP | [kits/README.md](kits/README.md) |
| `docs/` | user guides, the threat model and the public docs site | [docs/README.md](docs/README.md) |
| `.github/` | CI, nightly and release workflows | [tests/README.md](tests/README.md) and [release/README.md](release/README.md) |
| `.agents/` | the setup script that prepares a fresh Linux development sandbox | [tests/README.md](tests/README.md#orbs) |

[Changelog](CHANGELOG.md) · [Apache-2.0 licence](LICENSE) · [Contributing](CONTRIBUTING.md) · [Report a vulnerability privately](SECURITY.md)
