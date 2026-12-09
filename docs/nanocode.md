# VP with nanocode

[nanocode](https://nanocode.xyz) runs an agent on a **brain** and sends its commands to remote **hands**. Both are nanocode's terms; VP's own server is called the broker. On its own, nanocode keeps only model provider keys off the hands: every other credential a command needs (GitHub, cloud, registries, API keys) has to sit on each hand in the clear.

With VP under each hand, a hand holds only placeholders. Each hand is its own VP machine, so it has its own grants, its own audit trail and its own revoke, and a placeholder copied from one hand fails on another. The commands the nanocode brain sends need no `vp run`, and the hand's machine token never enters their environment, so it never shows up in nanocode's transcripts. Nothing in nanocode changes.

The checks in `tests/smoke/nanocode.sh` run this setup with a real nanocode brain, two hands and a revoke during the session.

## Set it up

You need a VP broker ([Getting started](getting-started.md)) and nanocode 0.7 on the nanocode brain and on each hand.

1. **On the VP broker**, register each hand as a machine and grant it what its commands need:

   ```sh
   vp machine add hand-1 100.64.0.11
   vp grant github-token --machine hand-1 --provider github
   ```

2. **On each hand**, run the install line the broker printed (`curl -sS -H 'Authorization: Bearer <code>' http://<broker>:9094/v1/install | sh`). It installs `vp`, the proxy CA and the machine's token.

3. **On each hand**, start the nanocode hand under `vp up`:

   ```sh
   vp up -- nc hand ws://<nanocode brain>:9000 --name hand-1
   ```

   To keep it running, use a systemd user unit (`~/.config/systemd/user/nanocode-hand.service`), with nanocode's runner token in a 0600 file:

   ```ini
   [Service]
   EnvironmentFile=%h/.config/nanocode/hand.env
   ExecStart=/usr/local/bin/vp up -- %h/.local/bin/nc hand ws://<nanocode brain>:9000 --name hand-1
   Restart=always

   [Install]
   WantedBy=default.target
   ```

4. **On the nanocode brain**, in the workspace where you run `nc`, write VP's instructions for the agent:

   ```sh
   vp setup nanocode
   ```

   This puts a marked VP section into `./AGENTS.md`, which nanocode's CLI reads at the start of every session, and into `~/.nanocode/AGENTS.md`. The CLI doesn't read that second file today; programs that embed nanocode as a library do. The text comes from `/etc/vp/AGENTS.md`, which the machine installer writes. If the nanocode brain isn't a VP machine, copy that file from a hand and point `VP_AGENTS_MD` at it.

## Model keys on the nanocode brain

nanocode's own model keys can come through VP too. Make the nanocode brain a VP machine (steps 1 and 2), grant it the provider, and start nanocode under `vp up`:

```sh
vp grant anthropic-key --machine nanocode-brain --provider anthropic
vp up -- nc
```

nanocode then holds an `ANTHROPIC_API_KEY` placeholder and its requests to Anthropic go through the proxy. The e2e checks verify this against the real Anthropic API with a mock key. For an OpenAI API key, nanocode also needs `NANOCODE_OPENAI_BASE_URL=https://api.openai.com/v1`, because it reads `OPENAI_API_KEY` only together with that variable; this path isn't covered by the checks yet. ChatGPT and Claude Code logins (`/login`) are files on the nanocode brain that VP doesn't manage.

## How it works

- `vp up` runs a relay on `127.0.0.1` that adds the machine's token to every request before it goes to the broker's proxy. Commands use `HTTPS_PROXY=http://127.0.0.1:<port>`, so the token is never in their environment, in `env` output or in a proxy error. The relay answers only the user that started it: it checks who holds the other end of each connection (on Linux in `/proc/net/tcp`, on macOS among its own user's processes), refuses everyone else, and refuses when it can't tell.
- `vp up` keeps `~/.config/vp/env` current: placeholders, proxy, CA and `VP_CATALOG`, rewritten within two seconds of a grant or a revoke. It starts the hand with `BASH_ENV` pointing at that file.
- nanocode filters credential-shaped names such as `OPENAI_API_KEY` out of the hand's environment before it runs a command. It then runs a login shell, which reads `BASH_ENV`, so the placeholders come back after the filter. nanocode notices when that file changes and reads it again, so the next command sees a new grant or misses a revoked one without restarting the hand.
- A revoke takes effect at the proxy immediately. A process that still holds the old placeholder gets `credential_revoked`.

## Limits

- A command run with `login: false` skips the login shell. It gets the placeholders that were current when the hand started, not later changes; the proxy still refuses revoked ones.
- The machine token is still in `~/.config/vp/token`, readable by the hand's user and so by any command on the hand. The instructions tell the agent never to print it. It works only from that machine's addresses.
- VP covers HTTP(S) credentials. SSH keys, database passwords used outside HTTP and nanocode's own runner token stay as they are.
- The proxy swaps echoed real values back to placeholders in response headers, bodies and trailers, including common encodings and streamed responses. This is not a guarantee against every transformation an upstream can make; an unrecognised form can still reach the hand and nanocode's session file. Trust the upstream you grant. See [response swap-back and its limits](../iron-proxy/README.md#swapping-back-in-responses-0014) and the [threat model](threat-model.md#what-vp-does-not-defend-and-why).
- `vp run -- <cmd>` still works on a hand, but it puts the token into that command's environment. Under `vp up` there is no reason to use it.
