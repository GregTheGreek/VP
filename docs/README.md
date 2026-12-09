# vp documentation

Start with [Getting started](getting-started.md) to install a broker, enroll a machine and make your first request through vp. These repository guides cover setup, integrations, operations and implementation details.

The public [documentation site](https://docs.vp.gregthegreek.com) provides task-focused guides. Its [Vocs source](site/README.md) is built and checked locally and in CI, separately from the installer.

## Use vp

| Guide | What you'll find |
| --- | --- |
| [Getting started](getting-started.md) | Requirements, installation, first request, upgrades and troubleshooting |
| [Integration kits](../kits/README.md) | Claude Code, Codex, Cursor, containers, CI and cloud sandboxes |
| [OAuth and API-token services](oauth.md) | Provider setup recipes, verification status and renewal limits |
| [nanocode](nanocode.md) | A broker behind nanocode's remote hands |
| [Operations](../install/README.md) | Installer options, password managers, networking, backups and recovery |

## Understand the boundaries

- [Threat model](threat-model.md): what vp protects, what it trusts and what it does not defend.
- [Product comparison](comparison.md): sourced, dated comparisons with Executor and Tailscale Aperture.
- [Security policy](../SECURITY.md): private vulnerability reporting and security upgrades.
- [Changelog](../CHANGELOG.md): release history and security fixes.
- [Licence](../LICENSE) and [third-party notices](../THIRD_PARTY_NOTICES).

## Work on vp

Read [AGENTS.md](../AGENTS.md) first. The code and the README beside it are the documentation; the [repository map](../README.md#repository-map) lists every folder. Implementation notes stay with their owners: [broker and machine client](../crates/README.md) ([vp](../crates/vp/README.md), [vp-machine](../crates/vp-machine/README.md)), [proxy patches](../iron-proxy/README.md), [end-to-end validation](../tests/README.md), [fuzzing](../fuzz/README.md), [installers and the tester site](../install/README.md) and [releases](../release/README.md).
