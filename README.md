# vp (vault proxy)

**API keys for your agents. Real keys stay on your broker.**

vp is a self-hosted credential broker for coding agents, scripts and CI jobs. It works with HTTP(S) tools that honour proxy settings, including Claude Code, Codex and curl.

Install it in your broker's terminal (an always-on Mac or Linux computer you own, not the one your agents run on). The line downloads the newest signed release from this repository, then opens a setup page that walks you through the rest:

```sh
curl -fsSL https://raw.githubusercontent.com/GregTheGreek/VP/main/install/get.sh | sh
```

Or let your coding agent guide you. Paste this prompt into Claude Code, Codex or another agent on the computer your agents run on:

```text
Onboard me to vp. Use https://docs.vp.gregthegreek.com/llms-full.txt and follow https://docs.vp.gregthegreek.com/start.md.
```

The agent tells you what to run on the broker. Do not let an agent run on the broker itself.

## How it works

1. A program on the agent machine holds a placeholder, never the real key.
2. Its requests go through the broker, a computer you own.
3. The broker swaps in the real key only for the host, method and path you granted, and logs it.

[Getting started](docs/getting-started.md) covers what you need, install options, pairing the agent machine and checking the first request. The [public docs](https://docs.vp.gregthegreek.com) have the same guides.

## Know the boundary

The broker reads real keys and decrypts proxied traffic. A grant permits every request within its rules; vp does not prevent misuse of allowed access or other data leaving. Passthrough grants expose real values. Read the [threat model and limits](docs/threat-model.md) before using real credentials. Claude.ai and ChatGPT subscription sign-ins don't go through vp.

## Repository map

Working on vp? Start with [CONTRIBUTING.md](CONTRIBUTING.md) and [AGENTS.md](AGENTS.md). The code and the README beside it are the documentation.

| Folder | Holds | Explained in |
| --- | --- | --- |
| `crates/` | the Rust workspace: `vp`, the broker's CLI and server, and `vp-machine`, the client every other machine runs | [crates/README.md](crates/README.md) |
| `iron-proxy/` | the pinned upstream proxy and vp's patches to it | [iron-proxy/README.md](iron-proxy/README.md) |
| `fuzz/` | the cargo-fuzz targets over vp's parsers, renderers and checks | [fuzz/README.md](fuzz/README.md) |
| `tests/` | the end-to-end test bed: smoke sections, fakes, VMs, installer and soak checks, lints | [tests/README.md](tests/README.md), and the READMEs in [fakes/](tests/fakes/README.md), [vm/](tests/vm/README.md) and [installer/](tests/installer/README.md) |
| `release/` | the scripts that build the release key, tag and sign a release and check its gate, and the keys allowed to sign a release | [release/README.md](release/README.md) |
| `install/` | the install line, the broker and machine installers, the updater and the release builds | [install/README.md](install/README.md) |
| `kits/` | one-command setups for Claude Code, Codex, Cursor, containers, CI, sandboxes and MCP | [kits/README.md](kits/README.md) |
| `docs/` | user guides, the threat model and the public docs site | [docs/README.md](docs/README.md) |
| `.github/` | CI, nightly and release workflows | [tests/README.md](tests/README.md) and [release/README.md](release/README.md) |
| `.agents/` | the setup script that prepares a fresh Linux development sandbox | [tests/README.md](tests/README.md#orbs) |

[Changelog](CHANGELOG.md) · [Apache-2.0 licence](LICENSE) · [Contributing](CONTRIBUTING.md) · [Report a vulnerability privately](SECURITY.md)
