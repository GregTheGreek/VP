# Kits

Each kit takes an enrolled machine to its first swapped request with one command. Every kit has an end-to-end check in `tests/smoke/` that runs with placeholders only:

| Kit | Check | Runs |
| --- | --- | --- |
| Claude Code, Codex, Cursor | `31-harnesses.sh` | the real Claude Code 2.1.331 and Codex 0.172.0, plus a stand-in for a Claude Code session and for Cursor's two shells |
| devcontainer and Docker sidecar | `32-devcontainer.sh` | real Docker builds of the sidecar, an agent container and a feature-built dev container |
| GitHub Actions | `33-actions.sh` | the action's `main.js` and `post.js` with the runner's `GITHUB_ENV`, `GITHUB_PATH` and `GITHUB_STATE` files; `.github/workflows/kit-actions.yml` runs it for real |
| Cloud sandboxes | `34-sandboxes.sh` | a stand-in: a sandbox with an empty disk that starts at a new address behind NAT each time |
| [Remote MCP and local Executor](mcp/README.md) | `39-mcp.sh` | MCP SDK 1.32.2 over Streamable HTTP and legacy SSE, long split-secret streams, and real Executor 1.6.11 local mode with account placeholders on both transports |

`kits/install-user.sh` installs the machine client without `sudo`, under `${XDG_DATA_HOME:-~/.local/share}/vp` (or `VP_HOME`), from `VP_BROKER`, `VP_PIN` (an https broker's key pin) and `VP_ENROLL` (a one-time code `vpe_…` or the machine's token `vpm_…`). It checks the build against the broker's `SHA256SUMS` like `install/machine.sh`, and writes nothing outside that directory. With `VP_ENROLL_AFTER` (a duration such as `6h`) set and a client that knows `vp enroll --after`, it enrolls with that deadline, so the broker sets it in the same step that issues the token. Containers, CI runners and sandboxes use it; a machine you own keeps using the broker's install line.

## Claude Code

On the broker: `vp grant anthropic --machine laptop --provider anthropic`, plus any tool keys (`--provider github --var GH_TOKEN` for `gh`; an MCP server over HTTP gets its own grant, such as `--var MCP_TOKEN --host mcp.example.com`, and `.mcp.json` names it as `${MCP_TOKEN}`). On the machine:

```sh
vp setup claude && CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1 vp up -- claude
```

`vp setup claude` writes VP's instructions into the project's `CLAUDE.md` and `~/.claude/CLAUDE.md`, says which keys are granted, and prints the start command. Under `vp up`, Claude Code and every command it runs get placeholders from VP's env file; the machine token stays in `vp up`'s relay. A revoke during a session makes the next model call fail: the proxy answers 403 with `credential_revoked`, and Claude Code prints that refusal's message ("Credential ANTHROPIC_API_KEY … was revoked …"). The audit has the code.

To use your Claude subscription instead of an API key, grant a `claude setup-token` token with `--provider anthropic --header Authorization --var CLAUDE_CODE_OAUTH_TOKEN` ([install/README.md](../install/README.md#claude-code)).

Limits: Claude Code's settings and policy calls to `api.anthropic.com/api/claude_code/*` are outside the `anthropic` preset and are refused; with `CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1` it carries on.

## Codex

On the broker: `vp grant openai --machine laptop --provider openai`. On the machine:

```sh
vp setup codex && vp up -- codex -c model_provider=openai-vp
```

`vp setup codex` writes the instructions into the project's `AGENTS.md` and `~/.codex/AGENTS.md`, and adds the `openai-vp` provider (which reads `OPENAI_API_KEY` and uses Codex's default OpenAI address) to `~/.codex/config.toml` once. `CODEX_CA_CERTIFICATE` comes from `vp up`. A ChatGPT login in `~/.codex/auth.json` isn't used for that provider.

Limit: OpenAI's 401 answer quotes a masked form of the key it got (its prefix and last four characters, such as `sk-proj-****abcd`), which the proxy's swap-back doesn't recognise, so Codex shows it and keeps it in `~/.codex/sessions`. The full key never reaches the machine.

## Cursor

Cursor can't run in an orb, so this kit is checked with a stand-in for its two shells, not with Cursor itself.

```sh
vp up &                     # or a login service; keeps ~/.config/vp/env current
vp setup cursor             # AGENTS.md for the project, one line in ~/.bashrc and ~/.zshenv
VP_ENV_FILE=~/.config/vp/env BASH_ENV=~/.config/vp/env cursor .
```

What we found (Cursor's docs, its forum and third-party tests, November 2026):

- **Cursor's own agent and chat requests, and your model keys, go to Cursor's servers**, never through a local proxy to the provider: "all requests are routed through Cursor's servers for final prompt building", also with your own API key. So VP can't hold Cursor's model key; put it in Cursor's settings or use Cursor's models. Setting `http.proxy` to VP's relay would only send Cursor's traffic to `*.cursor.sh` through VP's proxy, which isn't on the broker's allowlist; we don't recommend it.
- **Terminals and the commands the agent runs inherit the environment Cursor started with.** Started from a shell with `BASH_ENV` and `VP_ENV_FILE` set, the agent's non-interactive bash reads `BASH_ENV`; an interactive terminal reads `~/.bashrc`, and zsh reads `~/.zshenv`, where `vp setup cursor` sources `$VP_ENV_FILE`. Both then get the current placeholders, proxy and CA, and new grants and revokes show up in the next command. The token stays in `vp up`'s relay.
- **The `cursor-agent` CLI** honors `HTTPS_PROXY` (an `http://` URL) and `NODE_EXTRA_CA_CERTS`, but ignores `NO_PROXY`, so under `vp up` it would send its own Cursor traffic to VP's proxy and fail. Start it without VP's env; its commands still pick up the env file through `BASH_ENV`.

Unverified: everything above about Cursor itself. The check covers the two shell paths (bash with `~/.bashrc` interactive, bash with `BASH_ENV`), not Cursor's app, whose terminal profile, shell integration or a Dock/Start-menu launch may not pass the variables. Started from the Dock, Cursor doesn't see `VP_ENV_FILE`; start it from a terminal.

## Devcontainer and Docker sidecar

**Compose** (`kits/devcontainer/compose/`): the `vp` service builds from `Dockerfile.sidecar`, enrolls once with the one-time code given as the Compose secret `vp_enroll` (the file `vp-enroll-code`), keeps its token in its own volume and runs `vp up` on a fixed port. The `agent` service shares its network namespace and mounts only `vp-shared`, read-only: the env file of placeholders and the CA. The token is never in the agent's image, environment or volumes.

```sh
cd kits/devcontainer/compose && echo vpe_… >vp-enroll-code && docker compose up -d
docker compose exec agent sh -c '. /vp-shared/env; curl …'
```

**Feature** (`kits/devcontainer/feature/`): add it to `devcontainer.json` with the broker and pin as options. Inside the container, run `vp-devcontainer enroll vpe_…` once; the token goes to a volume (`/vp`), and `postStartCommand` restarts `vp up` on every start. Bash reads the placeholders through `BASH_ENV=/vp/env`. The code is typed after the build, so no image layer holds it.

On the broker, make the machine with `vp machine add NAME any` (a token-only machine, for a broker installed with `--no-tailnet`). The feature adds a `vp` user, and its entrypoint, which runs as root when the container starts, starts `vp up` as that user. The token is in `/vp/machine/token`, mode 0600, owned by `vp`, so the remote user's processes can't read it. `vp-devcontainer enroll CODE`, run as the remote user, drops the one-time code into `/vp/inbox`; the `vp` user enrolls with it and starts `vp up --allow-uid <remote user's uid>`. Its relay then serves the `vp` user and the remote user, and refuses everyone else; the env file holds only placeholders and the relay's address, so it is readable by both.

Limits: the remote user must not be root, and the container must start as root (the default; not with `containerUser` set to another user), or the entrypoint can't start `vp up` as its own user. The feature refuses to install for a root remote user. With `sudo` for the remote user, the agent can read the token anyway; leave it out of such images.

## GitHub Actions

```yaml
- uses: ./kits/github-actions
  with:
    broker: ${{ secrets.VP_KIT_BROKER }}
    pin: ${{ secrets.VP_KIT_PIN }}
    key: ${{ secrets.VP_KIT_KEY }}
```

Make the key on the broker once and store it as the `VP_KIT_KEY` secret:

```sh
vp machine key --count 500 --ttl 30d --name-prefix ci- --grant github-token=github --grant-ttl 6h
```

Each job enrolls as a new machine (`ci-1`, `ci-2`, …) with its own token and the key's grants, which end 6h after it enrolls even if nothing else revokes them. `vp machine key list` shows the uses left; `vp machine key rm ID` stops it. A one-time code still works in the `code` input, for one job.

The action installs the machine client into `RUNNER_TEMP`, enrolls, masks the code and the token, starts `vp up` and adds its placeholders and proxy settings to `GITHUB_ENV` for the later steps. GitHub reserves the `GITHUB_` prefix there, so a variable named `GITHUB_…` (the github preset's `GITHUB_TOKEN`) reaches later steps as `GH_…` (`GH_TOKEN`, which `gh` reads too). The same goes for bash steps reading `BASH_ENV`, so a step that sets its own `GITHUB_TOKEN` keeps it. It saves the broker, its pin, its CA and the token in the step's `GITHUB_STATE`, which later steps can't change, and tells the broker the runner's deadline (the `ttl` input, default 6h, GitHub's job limit) as part of enrolling (`vp enroll --after`; `vp leave --after` follows as a fallback for a broker whose client predates it): the broker cuts the runner's grants off then and revokes its token by itself. Its post step runs `if: always()` and calls `POST /v1/leave` itself from Node, with the saved token over a connection pinned to the saved key, reading nothing from the job's environment, `PATH` or `RUNNER_TEMP`. So a job that fails or is cancelled ends its grants too, and a later step that rewrites the `vp` in `RUNNER_TEMP` or points `VP_BROKER` elsewhere through `GITHUB_ENV` can't stop it.

The main step drops the key and code from its environment before it starts `vp up`, so no process that lives through the job carries the reusable key. A job cancelled while the main step runs revokes the runner it just enrolled at once: the action passes the runner's signal to `kit.sh`, which revokes with the token it holds.

Limit: later steps run as the same user as the runner. A step that rewrites the action's own files (`kits/github-actions/post.js` in the workspace, or the runner's Node) or kills the runner can still keep the post step from running; then the deadline ends the runner's access. The deadline is set by the broker in the same step that enrolls the runner, so a kill that can't be caught (SIGKILL, a lost machine) after the broker answered or before it did leaves a machine with a deadline or none enrolled. Only a broker whose client predates `vp enroll --after` falls back to `vp leave --after` after enrolling; a kill in that gap leaves a token with no deadline and only the key's `--grant-ttl` ends its grants, so always give the key one. While the installer runs, the key is in the command line of its `curl` and `vp enroll` calls, which other users and concurrent jobs on a shared self-hosted host can read; use one runner per host or a short-lived key there. Two uses of the action in one job share one directory, so the second wipes the first's files and leaves its `vp up` running until the runner ends it; use the action once per job. Keep `ttl` just above the job's `timeout-minutes`. Anyone who can read the `VP_KIT_KEY` secret can enroll machines until the key's count or `--ttl` runs out, so keep both small and remove the key when you stop using it.

`.github/workflows/kit-actions.yml` runs this on a GitHub-hosted runner, **only when triggered by hand** (Actions → kit-actions → Run workflow; tick `fail` to see a failed job revoke too). It skips with a notice until the secrets `VP_KIT_BROKER`, `VP_KIT_PIN` and `VP_KIT_KEY` exist, and then calls the GitHub API with the `GH_TOKEN` placeholder. Make its key with `vp machine key --count 20 --ttl 30d --name-prefix ci-kit- --grant github-token=github --grant-ttl 1h`. Use a broker that holds only a throwaway token, not your own.

## Cloud sandboxes

The first three are Amp orbs, boxd and E2B.

All three start fresh and often at a new address, so the broker knows the sandbox by its token alone (`vp machine add NAME any`, on a broker installed with `--no-tailnet`, TLS, behind NAT with `--public-port` and `--public-proxy-port`). Enroll once anywhere, keep the token as the sandbox's secret, and on each start:

```sh
VP_BROKER=https://<broker's public address>:<port> VP_PIN=<pin> VP_ENROLL="$VP_MACHINE_TOKEN" sh kits/install-user.sh
unset VP_MACHINE_TOKEN
~/.local/share/vp/bin/vp up -- <agent>
```

A `vpm_` token reinstalls without enrolling again, from any address. `vp revoke --machine NAME` on the broker ends every future start. The sandbox puts its secrets in the environment of every process it starts, so `unset` it as soon as the install has run. `vp up` and `vp run` also drop every variable whose value is the machine token before they start a program, under any name, so an agent started under them never inherits it. A process the sandbox starts outside them, such as a second terminal, still gets the secret: start agents only under `vp up`. The token is also in `~/.local/share/vp/token`, readable by the sandbox's user, as on any machine.

| Sandbox | Where the token lives |
| --- | --- |
| Amp orbs | a project secret (`VP_MACHINE_TOKEN`); put the install and `unset` lines in `.agents/setup` |
| boxd | an isolated machine (`--isolated --no-ssh`), the token added with `boxd machine exec`; a test VM only, never the broker's organization |
| E2B | the sandbox's `envs` at creation, from your secret store |

`34-sandboxes.sh` checks the recipe with a stand-in, not inside those sandboxes: each start has an empty disk and a new source address behind a NAT forward, installs from the token, gets its request swapped, and a made-up or revoked token gets nothing. Unverified: a run inside a real boxd VM or E2B sandbox.
