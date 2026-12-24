# Getting started

Install VP, finish its setup page, pair one machine and make one request with the real key swapped in.

## What you need

- **Broker:** an always-on Mac (macOS 11+) or Linux server with systemd (x86_64/aarch64); [keep agents off it](../install/README.md#agents-on-the-same-machine-as-the-broker).
- **Agent machine:** a different computer with Claude Code already installed.
- **API key:** an Anthropic key, or a Claude Code token from `claude setup-token` to use your Claude subscription ([Claude Code](../install/README.md#claude-code)), saved in a password manager: 1Password, Bitwarden Secrets Manager, HashiCorp Vault or OpenBao, or AWS Secrets Manager. VP hands out keys only from one of these.
- **Recommended:** [Tailscale](https://tailscale.com) signed in on both computers.

Enter secrets only at hidden prompts in your own terminal, never in agent chat.

## 1. Install the broker

Run this in the broker's terminal, so the real key stays off the agent machine; it downloads the newest signed release, then opens the setup page.

```sh
curl -fsSL https://vp.gregthegreek.com/install | sh
```

**Options**

- Flags, password managers and network choices: [install options](#install-options).
- **From source:** use the [Linux](../install/README.md#on-linux) clone path instead. A Mac installs releases, or builds made on Linux ([Mac](../install/README.md#on-a-mac)).
- **A set version:** put `VP_VERSION=X.Y.Z` immediately before `sh`.

## 2. Finish the setup page

Follow the setup page on the broker until it reaches Pair a machine; it connects your password manager, adds your Anthropic key from it by reference and chooses the network, so nothing secret goes through chat or a URL.

The install prints a backup key once (`vp-backup-key-1:…`). Save it in your password manager: the broker doesn't keep it, and no backup restores without it.

## 3. Pair the agent machine

On the setup page, pick the agent machine from the list of machines on your tailnet, or type its name and address. Then run the pairing line the page shows in a terminal on that machine, and type the one-time code the page shows at its hidden prompt.

```sh
curl -sS 'http://100.101.102.103:9094/v1/install?pair' | sh
```

**Options**

- Copy the line from the page: it has your broker's address, and on a public broker its certificate pin.
- The line installs VP, which may ask for your password for sudo, and ends with `vp is set up: this is machine laptop`. The setup page then shows the machine as paired.
- The code works once, only from that machine, for an hour. Run the line yourself, not through an agent, so the code stays out of its transcript.
- Pairing grants nothing: the machine gets its own token and no key until you grant one in the next step.
- Already installed: run `vp pair` there instead.

## 4. Make one request

Start Claude Code through VP on the agent machine and send one prompt; the setup page finishes when the broker swaps the real key in.

```sh
vp check
CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1 vp run -- claude
```

**Options**

- Accept the API key Claude finds; it is the placeholder.
- First prompt: `Reply with: vp is working`.
- Verify: require a model response and a matching `swapped` entry from `vp audit --machine laptop` on the broker ([details](#verify-the-first-request)).
- Revoke: `vp revoke --machine laptop` on the broker.
- Other agents: [integration kits](#kits).

## Install options

Options go after `sh -s --` in the install line, for example `curl -fsSL https://vp.gregthegreek.com/install | sh -s -- --store op`.

**Options**

- `--store op`, `bws`, `vault` or `aws`: connect that password manager during the install instead of in the setup page.
- `--yes`: skip choices; without Tailscale this may select public access.
- `--network private`: trusted LAN only, using plain HTTP; [all network choices](#choose-the-network).
- **1Password:** choose it in the setup page, then [register the key](#register-a-1password-key) before continuing.
- Password managers: choose one in the setup page's Your keys step, then register each key it hands out.

### Register a 1Password key

Run these on the broker because configuring the service account does not register its API key.

```sh
vp store list op
vp secret add anthropic 'op://YOUR_VAULT/YOUR_ITEM/YOUR_FIELD'
```

**Options**

- Replace the uppercase parts privately with the selected field.
- Use a dedicated vault and a [read-scoped service account](https://developer.1password.com/docs/service-accounts/get-started/).
- Other stores: [store setup](../install/README.md#on-linux).

### Choose the network

Append a network flag to the install command to choose how machines reach the broker.

**Options**

- `--network auto`: prefer Tailscale; `--yes` may otherwise select public access.
- `--network tailnet`: require Tailscale on both computers.
- `--network private`: use plain HTTP on a trusted LAN; allow TCP 8080 and 9094.
- `--network public`: use TLS; allow and forward TCP 8080 and 9094 to the broker.
- Linux port remapping: [public networking flags](../install/README.md#brokersh-linux).

**Note:** `vp-setup: ok` is not a remote-connectivity test; resolve `ports-unchecked` with pairing and `vp check` from the agent machine.

### Pair from the terminal

Run this on the broker to grant the machine access to Anthropic.

```sh
vp machine add laptop any --grant anthropic
```

**Options**

- `laptop`: choose a machine name.
- `any`: with Tailscale, replace this with the agent machine's `tailscale ip -4` address.
- `--grant anthropic`: use the registered secret and Anthropic preset.
- `--grant mykey=openai`: use a different secret and provider preset; `vp providers` lists presets.

#### Run the pairing line

Run the printed pairing line in your agent machine's terminal to enroll it without putting the one-time code in chat.

```text
Copy the broker's pairing line here, run it, and enter the code at its hidden prompt.
```

**Options**

- Already installed: run `vp pair` instead.
- Code expired: create a new one on the broker; codes last one hour.
- Timeout: fix firewall/NAT forwarding or use Tailscale.

### Check a machine

Run this on the agent machine to see what fails and what to do next.

```sh
vp check --json
```

### Verify the first request

Send this prompt in Claude to check that the provider accepts the request.

```text
Reply with: vp is working
```

Run this on the broker to confirm that VP injected the key for the same request.

```sh
vp audit --machine laptop
```

**Options**

- `--machine laptop`: use the name you enrolled.
- Finish only after both a model response and a matching `swapped` entry; a swap alone does not prove provider acceptance.

## Machines that start themselves

Run this on the broker to enroll up to ten CI jobs or agents with one reusable key.

```sh
vp machine key --count 10 --ttl 1h --grant anthropic
```

**Options**

- `--count 10`: maximum enrollments; each gets its own machine token.
- `--ttl 1h`: key lifetime; save the once-shown `vpk_…` privately and use it in place of a pairing code.
- `--grant anthropic`: grant Anthropic access to enrolled machines.
- Manage keys: `vp machine key list` and `vp machine key rm ID`.

## Kits

One command per harness or sandbox, from an enrolled machine to its first swapped request. [kits/README.md](../kits/README.md) has each one with its limits.

| Where the agent runs | Kit |
| --- | --- |
| Claude Code | [`vp setup claude`, then `vp up -- claude`](../kits/README.md#claude-code) |
| Codex | [`vp setup codex`, then `vp up -- codex -c model_provider=openai-vp`](../kits/README.md#codex) |
| Cursor | [`vp setup cursor`, then start Cursor with VP's env file](../kits/README.md#cursor) |
| nanocode | [`vp setup nanocode`, then `vp up -- nc hand …`](nanocode.md) |
| A dev container or Docker Compose | [a devcontainer feature, or a `vp up` sidecar](../kits/README.md#devcontainer-and-docker-sidecar) |
| GitHub Actions | [`uses: ./kits/github-actions`](../kits/README.md#github-actions) |
| Cloud sandboxes (Amp orbs, boxd, E2B) | [the machine token as a sandbox secret](../kits/README.md#cloud-sandboxes) |
| Remote MCP and local Executor | [Streamable HTTP and SSE with placeholder account secrets](../kits/mcp/README.md) |

## Every day

| You want to | Run (on the broker unless noted) |
| --- | --- |
| see what a machine holds, or its requests | the owner page, `vp list`, `vp audit --machine laptop` |
| stop a key working on a machine, now | `vp revoke <grant id>`, or `vp revoke --machine laptop` for all of them |
| a key that expires by itself | `vp grant … --ttl 4h` |
| see what a machine may use (on that machine) | `vp list` |

When an agent lacks a key, `vp run` and the proxy print a link to the owner page with the grant filled in; you choose the rules.

## Upgrading and security fixes

- **Find out about releases:** on [GitHub](https://github.com/GregTheGreek/VP), choose Watch → Custom → Releases. Releases marked **Security** in [CHANGELOG.md](../CHANGELOG.md) should be installed the same day; see [SECURITY.md](../SECURITY.md).
- **Automatic updates (brokers installed with the install line):** `vp update on` on the broker installs each new signed release within a day and rolls back by itself if the broker fails a check afterwards; `vp update off` stops it. They are off unless you turn them on. Either way, `vp version` and the owner page say when a newer release is out.
- **Upgrade the broker** with `vp update` on it, or by running its install line again (from a clone: `git -C vp pull && vp/install/broker.sh`). State, grants and settings are kept.
- **Then upgrade each machine** with the line its installer printed: `curl -sS -H "Authorization: Bearer $(cat ~/.config/vp/token)" http://<broker>:9094/v1/install | sh`.
- `vp version` on each machine shows what it runs. Don't install an older version over a newer one.

## Limitations and verification status

- Bitwarden Secrets Manager passed real-service listing, credential injection, mock-OAuth token storage/renewal/deletion and store migration on 2026-11-26 UTC ([dated evidence](../tests/README.md#what-each-section-of-smokesh-proves)). Real Bitwarden machine-account revocation and forced write outages remain untested. Vault/OpenBao and AWS Secrets Manager are tested against local stand-ins only; their real-service checks remain deferred.
- While the broker is asleep, off or off the tailnet, every agent's requests fail; they work again when it's back.
- Expiry can lag by about a second; revoking takes effect at once.
- Linux brokers installed from a clone build from source; the install line installs prebuilt builds. A Mac broker is a reboot-tested laptop only in simulation so far.

## When something fails

| It says | Do this |
| --- | --- |
| `WARNING: NO TAILNET` | Nothing, if internet or local-network access is what you want. Otherwise sign in to Tailscale and run the install line again. |
| `… from a password manager only` from `vp secret add` | Save the key in your password manager, then `vp secret add NAME <reference>` (`vp store list` shows them). |
| `… is not a registered machine` | On the broker: `vp machine add NAME <that address>` (or `any`), then try again. |
| a failed line from `vp check` | Its `Next:` says what to do. |

## Problems

Open an issue on the repository with what you ran, what it printed (remove tokens), and the output of `vp version` on the broker and the machine. Security problems go to [SECURITY.md](../SECURITY.md) instead, not an issue.
