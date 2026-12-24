# Install

Two kinds of machine: one **broker**, which holds the vault and runs the proxy, and any number of **machines**, which hold only placeholders and reach the internet through the broker. They talk over your tailnet. `tests/installer/install-e2e.sh` runs every step below on fresh VMs.

## 1. The broker

### The install line (a Mac or Linux, no clone)

On a Mac (macOS 11 or later) or on Linux with systemd (x86_64 or aarch64), with Tailscale connected:

```sh
curl -fsSL https://vp.gregthegreek.com/install | sh
```

Options go after `sh -s --`, for example `… | sh -s -- --stay-awake`. To upgrade, run the same line again. `VP_VERSION=X.Y.Z` immediately before `sh` installs that release instead of the newest. `install/get.sh` needs `curl` and `ssh-keygen`, and no GitHub account. It downloads the manifest of the newest release of this repository, checks its signature against the release keys it carries, downloads the installer, the proxy template and the builds for this computer, checks each file's SHA-256 against the manifest, and runs the installer with `--dist`. Nothing is compiled. [`../release/README.md`](../release/README.md#publishsh-and-the-signed-manifest) describes the manifest and what an install trusts, and [`../SECURITY.md`](../SECURITY.md) has the release keys' fingerprints.

Each release also holds a signed Mac installer package, `vp-macos.pkg`: see [Signed Mac installer](../release/README.md#signed-mac-installer).

Before you start:

- **Never run agents on the broker.** Any program running on the broker can forge the tailnet sign-in header to the owner page on loopback and grant itself every secret. Agents belong on other machines (section 2).
- **Use API keys or your own subscription.** A Claude subscription works for Claude Code through a token from `claude setup-token` (see [Claude Code](#claude-code)), and a ChatGPT plan works for Codex: sign it in on the broker (see [Codex](#codex)). 1Password and Bitwarden Secrets Manager have real-service test coverage; see [store setup](#on-linux) for setup and limits. A 1Password secret is added as `vp secret add openai op:op://<vault>/<item>/<field>`.

### On a Mac

Use the install line above: a Mac doesn't build VP. It asks for your Mac password once, then which password manager holds your keys and its settings, tokens with hidden input (Enter skips any of them; `--store op|bws|vault|aws` asks again later). [Getting started](../docs/getting-started.md) is the short version of this page.

To uninstall, run `/usr/local/lib/vp/broker-macos.sh --uninstall`, a copy the installer keeps.

To install your own builds, make them on Linux with `install/release.sh` (patched iron-proxy for darwin arm64 and x86_64, and, through `build-dist.sh`, the broker's `vp` and the machine client for every platform), copy `target/broker-builds` and `install/broker-builds.sha256` to the same paths in a checkout on the Mac, and run `install/broker.sh --dist target/broker-builds` there. `broker.sh` hands over to `install/broker-macos.sh`, which installs only files whose SHA-256 matches `install/broker-builds.sha256`. The builds are reproducible: `install/release.sh` on any Linux machine at the same commit gives the same checksums.

It installs the same layout as on Linux, with launchd instead of systemd:

| What | Where |
| --- | --- |
| `vp.proxy` (iron-proxy), `vp.serve` (`vp serve`), `vp.backup` (hourly) | `/Library/LaunchDaemons/vp.*.plist`, started at boot, restarted when they exit, run as the hidden `_vp` user (alias `vp`) |
| state, logs | `/var/lib/vp` (0700, `_vp`), excluded from Time Machine; logs rotate as on Linux |
| settings and the 1Password token | `/etc/vp/broker.env` (0600 root), excluded from Time Machine; `--op-token` asks again |
| backups | `/var/lib/vp-backups`, hourly; a run missed while the Mac slept runs on wake |
| `vp` for the owner | `/usr/local/bin/vp` (through sudo, as `_vp`) |

The address is `tailscale ip -4`, from whichever Tailscale CLI it finds (`PATH`, `/opt/homebrew/bin`, `/usr/local/bin`, or the app's own `/Applications/Tailscale.app/Contents/MacOS/Tailscale`), else the `100.64.0.0/10` address on a `utun` interface. The owner page goes behind `tailscale serve` as on Linux, and `broker.sh` opens it in the browser at the end (`--no-open` skips that).

**Why the token isn't in the Keychain.** The broker's services run at boot with nobody logged in, so they can only use the System keychain. An item there that a background service reads without a prompt is readable by every account on the Mac with `security find-generic-password`; one that is locked to an app (`-T ''`) can't be read by the service at all. A root-only file is the stronger of the two, so the token is asked for once and kept in `/etc/vp/broker.env`, which only root reads.

**Laptop realities.**

- **While the Mac sleeps, is off, or is off the tailnet, every agent fails** (the strict broker-down decision: `vp run` refuses to start, and programs already running get connection errors). They work again on wake, without a restart. `install/broker.sh --stay-awake` keeps the Mac from sleeping while it is on power (`caffeinate -s` as a launchd service; closing the lid still sleeps it unless an external display is attached); `--allow-sleep` undoes it. The choice is kept across re-runs.
- **Network changes and boot.** The services bind the tailnet address. When it is gone (Tailscale disconnected, or not yet connected at boot) they exit and launchd restarts them every few seconds until it is back.
- **OAuth renewals on wake.** `vp serve` checks its connections every second, so after a sleep past an access token's expiry it renews on wake. If GitHub isn't reachable yet (Wi-Fi still joining), the renewal fails, the owner page shows the error, and it retries every minute until it works. The refresh token lasts six months, so a Mac that sleeps for a week loses nothing.
- **The tailnet address can change** if the Mac is removed from the tailnet and added again. Re-run `install/broker.sh` then, and re-run the installer line on the machines.

Upgrade: `vp update`, or run the install line again (state, CA, tokens and settings are kept). Uninstall: `/usr/local/lib/vp/broker-macos.sh --uninstall` removes the services, binaries, `/usr/local/bin/vp`, and the `tailscale serve` entry and keeps the state, so a re-install picks up where it left off; `--uninstall --purge` also erases `/var/lib/vp`, `/etc/vp`, the backups and the `_vp` user. Restart the services: `vp restart` (or `vp restart proxy`, `vp restart serve`), or Restart broker on the owner page's Broker tab. Run a backup now: `sudo launchctl kickstart system/vp.backup`. `tests/installer/broker-macos-e2e.sh` runs all of this on a throwaway Mac.

The rest of this section (secrets, owner page, backups) applies to both. On a Mac, read `shred -u` as `rm -P`. The 1Password CLI is `brew install 1password-cli`.

### On Linux

From a clone, on a Linux box with systemd that has joined your tailnet, as a user with sudo:

```sh
git clone https://github.com/GregTheGreek/VP vp
vp/install/broker.sh            # or --ip ADDR (default: `tailscale ip -4`), --owner LOGIN (default: the broker's login)
```

It builds patched iron-proxy (the pinned tag plus `iron-proxy/patches`, with the pinned Go toolchain) and, with `install/build-dist.sh`, two builds of `vp` for every platform (static Linux x86_64 and aarch64 (musl) and macOS arm64 and x86_64): the broker's full `vp` (`vp-broker-PLATFORM`) and the machine client (`vp-PLATFORM`, the `vp-machine` binary), which holds only `vp run`, `vp up`, `vp list`, `vp enroll`, `vp pair`, `vp check`, `vp setup`, `vp leave` and `vp version` (`vp up` and `vp setup nanocode` are in [nanocode](../docs/nanocode.md)). Granting, secrets, provider presets and everything about how keys are stored are compiled only into the broker's build, so a machine holds none of it, and what its `vp list` shows about a grant (provider, rules in plain words) is the broker's answer. That script pins Rust (through rustup, installed if needed), zig as the linker and cargo-zigbuild, so the builds are reproducible. The same commit gives the same bytes on any Linux x86_64 or aarch64 machine, and `broker.sh` prints their `SHA256SUMS` for comparison. The first build takes about four minutes. Then it installs:

| What | Where |
| --- | --- |
| `vp-proxy.service` (iron-proxy) and `vp.service` (`vp serve`) | enabled, restart on failure and at boot, run as the `vp` system user |
| state: grants, machines, vault, CA, tokens, `audit.log`, `vp.log` | `/var/lib/vp` (0700, owned by `vp`) |
| addresses and 1Password settings | `/etc/vp/broker.env` |
| `vp` for the owner | `/usr/local/bin/vp`, which runs as `vp` on `/var/lib/vp` through sudo |
| the machine client, and `SHA256SUMS` | `/usr/local/lib/vp/dist`; the broker itself runs its full static Linux build (`vp-broker-linux-*`), which machines never get |

The proxy (`:8080`) and the machine endpoint (`:9094`: `vp run`, `vp list`, the catalog and the machine installer) listen on the tailnet address. The owner page (`:9095`) listens on loopback behind `tailscale serve` (see below), or on the tailnet address when Tailscale HTTPS is off. The broker's other ports stay on loopback. Re-running `broker.sh` upgrades the binaries and keeps the state. Logs: `sudo tail -f /var/lib/vp/vp.log /var/lib/vp/audit.log`. Both rotate at 64 MB, `audit.log` into `audit.log.1` … `audit.log.10` and `vp.log` into `vp.log.1` … `vp.log.10` (`VP_LOG_MAX`, `VP_LOG_KEEP` in `/etc/vp/broker.env`); `vp audit` reads all the audit files.

Secrets, then grants. VP hands out keys only from a password manager: 1Password, Bitwarden Secrets Manager, HashiCorp Vault or OpenBao, or AWS Secrets Manager. It never keeps a key's value itself. `broker.sh` asks which password manager holds the keys and for its settings (`--store op|bws|vault|aws` asks again on a later run); the rest of this section is what it writes to `/etc/vp/broker.env`, to set by hand instead. Real values come from 1Password: put `OP_SERVICE_ACCOUNT_TOKEN` (a service account with access to only the vault meant for VP) and `VP_OP_VAULT` in `/etc/vp/broker.env`, install `op`, and `vp restart` (the services read `broker.env` only when they start; the Broker tab says when it changed since; re-running the installer restarts them too). To try it with a fake value first:

```sh
vp secret add openai 'op:op://vp/OpenAI/credential'
```

A broker from before this rule may still hold keys it was given directly (`vp check` fails each one: `kept on this broker`). They keep working until you move them. Save each in your password manager as an item named like its secret, with one field, then run `vp store switch op` (or `bws`, `vault`, `aws`). It repoints each secret at its item, deletes the broker's copy, and leaves grants and placeholders as they are. `--map NAME=REF` names an item with another name.

VP keeps the tokens of the accounts you connect (`vp connect oauth2`, or **+ Connect an account** on the owner page) in your password manager and renews them there, so it needs write access somewhere. In 1Password and Bitwarden, give it a separate vault or project for them, and your keys' vault or project can stay read-only: create the service account (1Password) with read access to `VP_OP_VAULT` and read and write access to a second vault, or give the machine account (Bitwarden) read access to `VP_BWS_PROJECT` and read and write access to a second project. Then pick that vault or project under **Where VP saves sign-in tokens** on the setup page, or set `VP_OP_TOKENS_VAULT` or `VP_BWS_TOKENS_PROJECT` in `/etc/vp/broker.env` and restart. Left unset, tokens go in the vault or project with your keys, which then needs write access. VP never lists or imports the tokens vault. Accounts connected before keep their tokens where they are until you move them with the Broker tab's button or `vp connect move`. In Vault and AWS, VP writes only under `vp-oauth/` and to `vp-oauth-*`, so their policies below already keep the rest read-only.

Bitwarden Secrets Manager works next to 1Password (1Password stays the default). In Bitwarden, create a machine account with access to only the project meant for VP (read and write if connected accounts' tokens go there too; see above) and an access token for it. Put `BWS_ACCESS_TOKEN=<that token>` and `VP_BWS_PROJECT=<the project's ID>` in `/etc/vp/broker.env` (and `BWS_SERVER_URL=https://vault.bitwarden.eu` or your self-hosted server, if not bitwarden.com). Install `bws` from [its releases](https://github.com/bitwarden/sdk-sm/releases?q=bws) into `/usr/local/bin` (check it against the release's `bws-sha256-checksums-*.txt`), then restart VP and the proxy. `vp store list bws` lists the project's secrets by ID and `project › key`, and the catalog and owner page list them as they do 1Password fields. A secret names one by its ID: `vp secret add anthropic bws:<secret id>`. The proxy reads it by running `bws secret get <id>` (iron-proxy patch 0008), so the value never touches the broker's disk. `bws` takes values only as command-line arguments, so while VP writes renewed OAuth tokens to Bitwarden (a few milliseconds, every few hours) they show in the broker's process list; keep other users off the broker, as for the owner page below.

Bitwarden's real-service checks passed on 2026-11-26 UTC: project/secret listing, credential injection, owned OAuth token CRUD and renewal against a local mock OAuth provider, and store migration into and out of Bitwarden. This did not test live GitHub OAuth, real machine-account revocation or forced Bitwarden write outages; revocation and outage checks remain stand-in-only. See the [dated evidence](../tests/README.md#what-each-section-of-smokesh-proves). Real Vault/OpenBao and AWS Secrets Manager checks remain deferred; their coverage below is against local stand-ins.

AWS Secrets Manager works the same way, alongside 1Password or instead of it. Set `VP_AWS_SM_REGION` in `/etc/vp/broker.env`, install the AWS CLI on the broker (`aws`; `VP_AWS` names another path), and give the broker AWS credentials the CLI and iron-proxy both find: an instance role, or `AWS_ACCESS_KEY_ID` and `AWS_SECRET_ACCESS_KEY` in `broker.env`. The identity needs `secretsmanager:ListSecrets`, `BatchGetSecretValue` and `GetSecretValue` on the secrets VP may offer, and, for `vp connect oauth2 NAME --preset github --store aws`, `CreateSecret`, `PutSecretValue`, `DeleteSecret` and `TagResource` on `vp-oauth-*`. A reference is `aws:NAME` for a whole secret or `aws:NAME#KEY` for one key of a key/value secret (the name or ARN), as in `vp secret add openai 'aws:prod/openai#api_key'`; `vp store list aws` lists them. Backups to an S3-compatible store other than AWS use the same `AWS_*` keys, so pair that with an instance role for Secrets Manager, not keys.

HashiCorp Vault and OpenBao work the same way, through a KV version 2 engine. Set `VAULT_ADDR`, `VAULT_TOKEN` and `VP_VAULT_MOUNT` (the mount VP lists, such as `secret`) in `/etc/vp/broker.env`, plus `VAULT_NAMESPACE` (Vault Enterprise) or `VAULT_CACERT` (a private CA) if you need them. VP and the proxy both read these. The token's policy needs `list` on `MOUNT/metadata/*` for listings and `read` on the secrets VP may hand out, and, for `vp connect oauth2 NAME --preset github --store vault`, `create`, `update`, `read` and `delete` on `MOUNT/data/vp-oauth/*` and `MOUNT/metadata/vp-oauth/*`. A reference is `vault:MOUNT/PATH#FIELD`, as in `vp secret add openai 'vault:secret/openai#api_key'`; `vp store list vault` lists the paths (fields aren't listed, so name the field yourself). VP needs `curl` on the broker. Tested against OpenBao 2.7 and Vault 2.2 dev servers with a root token only.

Owner page: `https://<broker>.<tailnet>.ts.net/`, which `broker.sh` prints. Open it from any of your devices on the tailnet and you are signed in, with no token. `broker.sh` runs `tailscale serve --bg --https=443 http://127.0.0.1:9095`, so tailscaled serves the page with a real certificate on the broker's MagicDNS name and passes it to `vp serve --ui` on loopback. tailscaled removes any `Tailscale-User-Login` header the browser sent, sets it from the caller's tailnet identity, and never sets it for tagged nodes. `vp serve` signs in a request only when that login equals `VP_OWNER` in `/etc/vp/broker.env`. `broker.sh` sets it to the login the broker runs as, or to `--owner LOGIN` (for example `you@github`, as `tailscale whois` shows it), which a tagged broker needs. Machines (`tag:agent`) never get a login, and a registered machine gets 403 anyway. A POST without the token must come from the page itself (`Origin` or `Sec-Fetch-Site`), so another site can't make your browser revoke or grant.

- The first run asks you to enable HTTPS certificates for the tailnet (DNS page of the admin console) and waits up to 10 minutes. Your devices also need access to the broker's port 443 in the tailnet policy.
- `broker.sh` doesn't replace another app already served on port 443. Then, or when `tailscale serve` fails, the page stays at `http://<broker tailnet IP>:9095/#token=<token>`, with the token from `sudo cat /var/lib/vp/ui-token`. Restrict it to your own devices with a Tailscale ACL.
- The token still works behind `tailscale serve` (`https://<broker>…ts.net/#token=<token>`).
- `vp serve` believes the header only from tailscaled itself: the connection to `127.0.0.1:9095` must belong to root, which it checks with the kernel's socket table (`/proc/net/tcp` on Linux, `net.inet.tcp.pcblist_n` on macOS). Any other program on the broker that sends the header, as any user, gets 401. tailscaled runs as root on Linux, as the Standalone Mac app (the system extension) and as Homebrew's `tailscaled`. The Mac App Store Tailscale runs as you, so with it the page asks for the owner token.
- A request through `tailscale serve` that comes from the broker itself (from its own tailnet address or loopback) is refused as well, because any program on the broker can open `https://<broker>…ts.net/` and tailscaled would add your login. On the broker, sign in with the owner token (`sudo cat /var/lib/vp/ui-token`); `broker.sh` prints both, and the Mac installer opens the page with the token.

### Private addresses

The proxy refuses to connect to private addresses, even for a granted host: loopback, RFC1918 (`10/8`, `172.16/12`, `192.168/16`), the tailnet range `100.64/10`, link-local (cloud metadata included), `0/8`, `198.18/15` and their IPv6 counterparts (`upstream_deny_cidrs` in the template). It checks the address after the DNS lookup, so a public name that resolves to a private address is refused too. The request gets a 502 and the proxy logs `denied by upstream_deny_cidrs`. This keeps a grant, a wrong DNS record or DNS rebinding from turning the broker into a way into your tailnet or LAN.

To grant a host on your own network, replace the list with one line in `/etc/vp/broker.env`, then `vp restart proxy`. Keep the metadata addresses and leave out only the range you need, for example:

```
IRON_PROXY_UPSTREAM_DENY_CIDRS=0.0.0.0/8,100.64.0.0/10,127.0.0.0/8,169.254.0.0/16,172.16.0.0/12,192.168.0.0/16,198.18.0.0/15,::/128,::1/128,fc00::/7,fe80::/10
```

That line opens `10/8` and keeps everything else closed. `broker.sh` keeps the line on later runs.

### Agents on the same machine as the broker

What an agent (or any program) running as you, or as another user without sudo, on the broker can't do:

- sign in to the owner page: the tailnet login only counts from tailscaled (above), and the owner token is in `/var/lib/vp/ui-token`, mode 0600, owned by `vp` (`_vp` on a Mac).
- read the state, the CA key, the machine tokens, the management key or the backups: `/var/lib/vp` and `/var/lib/vp-backups` are 0700 `vp`, and `/etc/vp/broker.env` (store tokens) is root-only. The broker has no backup private key to read.
- run owner commands: `/usr/local/bin/vp` runs `sudo -u vp`, which needs your password or a sudo rule.
- reload the proxy through its management API (`127.0.0.1:9092`): every call needs the key in `/var/lib/vp/mgmt-token`. Metrics (`127.0.0.1:9090`) answer only `/healthz`.
- finish `vp connect oauth2 --create-app github` with its own app: the page on `127.0.0.1:8787` serves the form only at the link VP printed, which carries a random state, and `/done` needs the same state.

What it can still do, by design:

- **use the broker's own grants.** Programs on one machine can't be told apart, so an agent on the broker gets whatever is granted to the broker's machine (`vp list --mine`), like any machine. Don't register the broker as a machine, or grant it only what you would give an agent.
- **anything you can do, if it runs as you and you have sudo without a password, or it can wait for you to type it.** `sudo` caches your password for a few minutes per terminal; an agent in that terminal can then run `vp grant` and read every file above. Give agents their own user without sudo, or keep them on another machine.
- **anything at all as root.** Root on the broker beats every check here: it reads the vault, the store tokens and the CA key, and can impersonate tailscaled.

For the strongest setup, keep the broker on a machine of its own and run agents elsewhere on the tailnet.

On any other machine, `vp list` shows what that machine has been granted and the other secrets added to VP that it could ask for, by name only (`--json` for agents). Items in the stores that aren't added to VP stay hidden from agents; on the broker, `vp list` stays the owner's view of every machine and `vp list --mine` shows the broker's own machine. The machine installer also writes `/etc/vp/AGENTS.md`, which tells agents how to use `vp list` and read VP's JSON refusals (`credential_outside_rules`, `not_granted`, …), and puts it in a marked block in `~/.claude/CLAUDE.md`, `~/.codex/AGENTS.md` and Amp's `~/.config/amp/AGENTS.md`, so every Claude Code, Codex and Amp session on the machine knows VP. Without it, a session that finds only a placeholder in its environment doesn't know it may use it.

Grant links: when an agent lacks a secret, `vp run`, the catalog and revoked or expired denials print a link such as `Grant it: http://100.64.0.1:9095/grant?machine=vm-3&secret=openai`, which opens the owner page with that grant filled in. The link names only the machine and the secret; you choose the rules and mode. `broker.sh` points it at the `tailscale serve` URL when it sets that up, else the tailnet address (`VP_UI_URL` in `/etc/vp/broker.env`); `--ui-url URL` overrides it.

### Backups

On from the start. `broker.sh` creates the backup key pair, prints the private key once, and takes the first backup. After that `vp-backup.timer` runs `vp backup run` every hour. Each backup is encrypted and lands in `/var/lib/vp-backups`, which keeps the newest 48. The owner page's top line shows when the last backup worked and where it was copied. If a run failed it shows the reason, and it warns when backups are stale (no success in a day) or stay on the broker only. A failed run also fails `vp-backup.service` and writes `vp: backup run FAILED: …` to `vp.log`.

Two things to do once:

1. **Save the backup key in your password manager.** The install prints it once, as `vp-backup-key-1:…`, and never writes it to disk. Every restore needs it. The broker holds only the public key (`/var/lib/vp/backup.pub`), so it can write backups but never read them. Backups are post-quantum: each is sealed with X-Wing (ML-KEM-768 combined with X25519) and AES-256-GCM, so a copy taken now stays closed to a future quantum computer. A broker installed before this has `/etc/vp/backup.key` (P-256, which a quantum computer could break), and the owner page asks to replace it: as the vp user, `vp backup init` makes the new pair and prints its key. Keep the old key until the backups made with it have expired.
2. **Choose where copies go.** Set one line in `/etc/vp/broker.env`. No restart is needed: the next run reads it.

| `VP_BACKUP_TO=` | Copies go to |
| --- | --- |
| `vpstore@nas:vp-backups` | another machine (a tailnet peer) over ssh. It needs only a shell, no rsync. Authorize the backup job's key there: `sudo cat /etc/vp/backup/.ssh/id_ed25519.pub`. Its host key is trusted on first use |
| `s3://BUCKET/vp` | AWS S3, with `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY` and `AWS_REGION` in `broker.env` too |
| `https://HOST/BUCKET/vp` | any S3-compatible store (R2, B2, MinIO, Garage), path-style, with the same keys |
| `/mnt/backup/vp` | a mounted disk or share. Add the path to the unit's `ReadWritePaths` with `systemctl edit vp-backup.service` |
| `'sh:rclone copy "$VP_BACKUP_FILE" remote:vp'` | any command, with `VP_BACKUP_FILE` and `VP_BACKUP_DIR` set. Retention there is up to the command |

The copy keeps the newest `VP_BACKUP_KEEP` (default 48), like the broker does. Run a backup now with `sudo systemctl start vp-backup.service`. To change the schedule, run `sudo systemctl edit vp-backup.timer` (`[Timer]`, `OnCalendar=`, then for example `OnCalendar=*:0/15`).

OAuth connections (`vp connect`) keep their tokens in 1Password, so any backup restores a connection that renews: renewals need no backup of their own. Reinstalling with `broker.sh` removes the `vp-backup.path` unit that older installs ran after each renewal.

**Restore** on a new broker: fetch the newest copy (`scp vpstore@nas:vp-backups/broker-<time>.vpbak .`, or from the bucket), then:

```sh
vp/install/broker.sh                       # the services, with an empty /var/lib/vp
sudo systemctl stop vp vp-proxy
(umask 077; printf '%s\n' 'vp-backup-key-1:…' >backup.key)   # your saved key; the restored broker keeps encrypting to it
sudo env VP_STATE=/var/lib/vp VP_BASE=/etc/vp/iron-proxy.base.yaml /usr/local/lib/vp/vp restore broker-<time>.vpbak --key backup.key --force
shred -u backup.key
sudo chown -R vp:vp /var/lib/vp && sudo systemctl start vp-proxy vp
```

`tests/vm/backup-offsite-vm.sh` runs all of this on two fresh VMs: the schedule, copies over ssh and to S3, retention on both sides, restores from both copies, and failures on the owner page.

### Automatic updates

Off by default; nothing updates a broker by itself unless its owner turned them on. `vp update` installs a newer release by hand whether they are on or not. They are available on a broker installed with the install line (`curl -fsSL https://vp.gregthegreek.com/install | sh`) or the Mac installer package, which pin the release keys and the release site in `/etc/vp/update/` (`release.pub`, `site`). A broker installed from a clone has nothing pinned, and `vp update on` says so.

| Command (on the broker) | Does |
| --- | --- |
| `vp update` | checks and installs the newest signed release now, with the same health check and rollback as an automatic update (`vp update now` does the same) |
| `vp version` or `vp update status` | the version, whether automatic updates are on, whether a newer release is out, and how the last update went |
| `vp update on` | turns automatic updates on |
| `vp update off` | turns them off |
| `vp update back` | goes back to the programs from before the last update (binaries, iron-proxy, the proxy template, units), keeping today's grants, machines, tokens and settings, and turns automatic updates off so it stays there |
| `vp update check` | checks for a newer release now |
| `vp update reminders off` | stops the daily version check behind the reminders (`on` brings it back) |

**The reminder.** Every broker installed with this version or later runs `vp-update.timer` (Mac: launchd `vp.update`) once a day at a random time. Without automatic updates it only fetches the newest release's manifest from GitHub (`releases/latest/download/manifest`): one anonymous GET with no token, cookie, version or ID, a 20-second timeout, and no internet just records that the check failed. It writes `/var/lib/vp/update.status`, and only that local file is read by `vp version`, `vp update status`, the owner page (Broker tab, and the top line when a release is out or an update failed) and `vp serve`, which writes one line to `vp.log` when it starts. Nothing on the `vp run` path waits on the network. Machines show nothing: they get their client from their broker, with their own install line.

**An update**, run by `/usr/local/lib/vp/update.sh` as root:

1. Fetch the newest release's signed manifest and verify it against the pinned key, never one the site serves. It must be a different build with a later `published` time than the installed one (`/etc/vp/update/installed`), so an older signed manifest can't be replayed, and not a build that failed here before (`/etc/vp/update/failed`).
2. Download each file it lists from that release (`releases/download/v<version>/<name>`) into a root-only staging directory under `/var/lib/vp-update`, and check every SHA-256.
3. Take VP's state lock (`/var/lib/vp/.lock`; the vp user creates it if it is missing, and root opens it without following a symlink and only if it is a plain file, because the vp user owns that directory), so `vp grant`, `vp revoke` and the owner page's changes wait until the update is done and a rollback can't undo one.
4. Snapshot the install: `/usr/local/lib/vp`, `/usr/local/bin/vp`, `/etc/vp`, the units or plists and `/var/lib/vp`, without the logs.
5. Run the release's own installer with `--dist` and the options the broker was installed with (`/etc/vp/update/args`), as running the install line again does: the new template, iron-proxy and units; the CA, TLS certificate, tokens, grants, machines, backups and settings are kept.
6. Check health for up to 60 seconds: the services are active and haven't restarted since, a request through the proxy's tunnel listener gets iron-proxy's answer (a TLS handshake against the broker's CA without a tailnet), the owner page reports the proxy took VP's config, the machine endpoint answers, and every machine and active grant from before is still there.
7. If the installer or the check fails, restore the whole snapshot (the logs stay as they are; nothing else can change state meanwhile, since the lock is held), restart and check again, and skip that build from then on. The unit's own `vp apply` (`ExecStartPre`) renders without taking the lock the update holds, or neither the new install nor the rollback could start the proxy. The result shows in `vp version` and on the owner page; the installer's output is in `/var/lib/vp-update/last.log`.

Only one `update.sh` runs at a time (a root lock in `/var/lib/vp-update`). From the start of step 3 `update.sh` ignores hangup, interrupt and terminate (an ssh drop, Ctrl-C, `systemctl stop vp-update`), and so do the installer and the check it starts, so the switch always ends healthy or rolled back; only a kill that can't be caught (SIGKILL, power loss) leaves a half-installed broker, and `/etc/vp/update/installed` then already names the new build. A missing `grants.tsv` is an empty grant list for the check, not a failure to list. What a site answers is never shown: the status keeps only HTTP codes and the signed manifest's fields, without control characters. On a Mac the snapshot names `/private/etc` and `/private/var`, so restoring never extracts through a symlink.

Machines keep their client and token; their requests fail for the few seconds the proxy restarts, as with a manual upgrade.

**What GitHub can do.** Whoever controls this repository's releases can serve any manifest, but an opted-in broker installs only what a pinned release key signed, so they can only hold updates back or claim there are none; they can still change `get.sh` for the next person who runs the install line by hand. Only a release YubiKey, touched by the maintainer, can put code on an opted-in broker, within a day.

`tests/installer/broker-macos-e2e.sh release DIST` checks this on a Mac against a release served locally: a newer release, opting in, an update, going back, a tampered file and a changed manifest.

## 2. A machine

**Register it on the broker**, by tag or by name:

```sh
vp machine import                    # every node tagged tag:agent (never the broker itself)
vp machine add laptop-vm 100.64.0.7  # or one machine by its tailnet IP (`tailscale ip -4` on it)
```

Tagged nodes need a rule in the tailnet policy before they can reach the broker:
`{"src": ["tag:agent"], "dst": ["tag:broker"], "ip": ["tcp:8080", "tcp:9094"]}` (with the broker tagged `tag:broker`, or its own user or IP as `dst`).

Each new machine gets a **one-time enrollment code**, printed with the line to run on it (valid for an hour, from that machine's addresses only).

**Then, on the machine,** run the line the broker printed:

```sh
curl -sS -H 'Authorization: Bearer vpe_…' http://<broker tailnet IP>:9094/v1/install | sh
```

The broker serves this script only to registered machines that show their code. An unregistered one gets the `vp machine add` line to run. The script ends with the handshake: `vp enroll` trades the code for the machine's own token (`vpm_…`, 256 random bits), which it keeps in `~/.config/vp/token` (0600). The broker keeps only the token's SHA-256, and the code stops working. It works on Linux (x86_64 or aarch64, any libc, since the build is static) and macOS (Apple silicon or Intel). It picks the machine client build for the machine's OS and architecture (run, up, setup, list and enroll; any other command says it is the owner's, on the broker), checks it against the broker's `SHA256SUMS`, which the script carries, and installs nothing on a mismatch. It installs that `vp` and the proxy CA to `/etc/vp/ca.crt`, plus a `/usr/local/bin/vp` that points `vp run` at the broker. The CA goes only into `vp run`'s children, never the system trust store. Then it makes one request through the proxy and prints the machine's name, the build's checksum and the CA's fingerprint; compare them with the ones `broker.sh` printed. Re-run it after upgrading the broker, with the token instead of the code (`curl -sS -H "Authorization: Bearer $(cat ~/.config/vp/token)" …/v1/install | sh`; the installer prints this line).

### Machine tokens

The broker knows a machine by two things that must agree: its tailnet address and its token. Every call to the broker (`vp run`, the installer, the catalog) carries the token, and `vp run` puts it in the program's proxy URL (`http://vp:TOKEN@broker:8080`), so the proxy checks it on every tunnel too. A placeholder copied to another machine fails (wrong address), and so does one used on its own machine by a program that skips `vp run`'s proxy settings (`credential_no_client_credential`). The token alone is useless from any other address. The token is not secret from programs under `vp run`: it is in their environment, as the placeholders are. It never leaves the machine except to the broker and the proxy, which never forward it.

| Command (on the broker) | What it does |
| --- | --- |
| `vp machine list` | each machine's addresses and token state: `token`, `enrollment pending`, `token revoked`, or `address only` |
| `vp revoke --machine NAME` | revokes the machine's token and its active grants at once; its `vp run` refuses to start |
| `vp machine token NAME` | re-enrolls: a new one-time code; the old token stops working at once. Run the installer line it prints on the machine |
| `vp machine rm NAME` | forgets the machine, its token with it |

**Upgrading from addresses only:** machines registered before tokens keep working by address alone, and `vp machine list` shows them as `address only`. Run `vp machine token NAME` on the broker and the installer line it prints on each machine; from then on that machine needs its token.

## 3. Using it

Each program runs under `vp run`, which gives it this machine's placeholders, the proxy and the CA, for that process only. Grants are made on the broker, per machine: every program under `vp run` on that machine gets the same grants, because programs on one machine can't be told apart. A machine has at most one active grant per variable: a new grant for it revokes the old one, whose placeholder stops working at once.

### Claude Code

```sh
# broker
vp grant anthropic --machine laptop-vm --provider anthropic
# machine
vp run -- claude
```

Claude Code reads the placeholder from `ANTHROPIC_API_KEY` and sends it as `x-api-key`. The first interactive start asks once whether to use this API key; say yes. `claude -p` uses it directly. Under `vp run` only `api.anthropic.com` is reachable, so Claude's telemetry and update checks fail; `CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1` turns them off.

To use your Claude subscription instead of an API key, run `claude setup-token` on any computer with a browser, save the token it prints in your password manager, add it on the broker as a secret (`vp secret add claude-sub op:op://<vault>/<item>/<field>`) and grant it with the Anthropic preset's rules, Claude Code's header and its variable:

```sh
vp grant claude-sub --machine laptop --provider anthropic --header Authorization --var CLAUDE_CODE_OAUTH_TOKEN
```

Claude Code reads the placeholder from `CLAUDE_CODE_OAUTH_TOKEN` and sends it as `Authorization: Bearer`. The token lasts a year; run `claude setup-token` again and update the item before it ends.

### Codex

```sh
# broker
vp grant openai --machine laptop-vm --provider openai
```

On the machine, add a provider that reads the key from the environment to `~/.codex/config.toml` (Codex otherwise uses its own login in `~/.codex/auth.json`):

```toml
[model_providers.openai-vp]
name = "OpenAI through vp"
base_url = "https://api.openai.com/v1"
env_key = "OPENAI_API_KEY"
wire_api = "responses"
```

```sh
vp run -- codex -c model_provider=openai-vp
```

If Codex is also signed in to ChatGPT, it logs errors for `chatgpt.com` (its ChatGPT-only features), which isn't reachable under `vp run`; model calls go to the provider above. Tested with codex-cli 0.166 and 0.171.

**On a ChatGPT plan instead of an API key**, sign the plan in on the broker once, with **Sign in with ChatGPT** on the owner page's Secrets tab or `vp connect oauth2 chatgpt --preset chatgpt`, and enter the code it shows at auth.openai.com/codex/device. The broker keeps the tokens in your password manager and renews them. Then:

```sh
# broker
vp grant chatgpt --machine laptop-vm --provider chatgpt
```

The machine gets a placeholder in `CHATGPT_ACCESS_TOKEN`, good for `chatgpt.com/backend-api/codex/*` only, and the proxy adds the plan's `chatgpt-account-id` header to the requests that carry it. `vp setup codex` on the machine adds this provider to `~/.codex/config.toml`:

```toml
[model_providers.chatgpt-vp]
name = "ChatGPT plan through vp"
base_url = "https://chatgpt.com/backend-api/codex"
env_key = "CHATGPT_ACCESS_TOKEN"
wire_api = "responses"
```

```sh
vp up -- codex -c model_provider=chatgpt-vp
```

Codex then never holds the plan's tokens and never refreshes them; `~/.codex/auth.json` isn't used. This is the Codex CLI's own sign-in, so every machine you grant it to spends that one ChatGPT plan, and OpenAI hasn't said whether its terms allow that outside Codex. The broker side is checked end to end against a stand-in for auth.openai.com and chatgpt.com; a real plan and a real Codex run through it are not yet tested.

### A plain script

```sh
# broker: any secret, any host
vp grant mock-openai --machine laptop-vm --var API_TOKEN --host httpbin.org --path '/anything/*'
```

```python
# demo.py: reads the variable like any secret; the proxy swaps it on the way out
import json, os, urllib.request
req = urllib.request.Request("https://httpbin.org/anything/demo", headers={"Authorization": "Bearer " + os.environ["API_TOKEN"]})
print(json.load(urllib.request.urlopen(req))["headers"]["Authorization"])   # httpbin echoes the real value
```

```sh
vp run -- python3 demo.py
```

curl, Node, Python (`urllib`, `requests`, `httpx`), Go, git, Deno, Bun and the AWS SDKs pick up the proxy and CA from `vp run`; see `tests/README.md` for each runtime's variables, `vp.schema` for picking variables per program, and passthrough grants for values that can't be proxied.

On the broker, `vp audit --machine laptop-vm` shows each request with its grant, and `vp revoke` stops a grant at once: its placeholder then gets a `credential_revoked` 403.

## 4. The install scripts

Each script runs from a checkout (`install/…`) unless it says otherwise. The release scripts, `release.sh` and `publish.sh`, are maintainer tools described in [`../release/README.md`](../release/README.md). They are read at runtime by machines and Macs, so `machine.sh` and `get.sh` stay POSIX `sh`; the rest are bash.

### broker.sh (Linux)

```sh
install/broker.sh [--network auto|tailnet|public|private|local] [--ip ADDR] [--no-tailnet [--bind ADDR] [--public-port PORT] [--public-proxy-port PORT]] [--owner LOGIN] [--ui-url URL] [--store op|bws|vault|aws] [--yes] [--dist DIR]
```

`--dist DIR` installs the prebuilt `vp-broker-linux-*`, `iron-proxy-linux-*` and machine clients from DIR instead of building them, after checking each against `install/broker-builds.sha256` (which `install/release.sh` writes next to its builds, and each release holds), and refuses any that differ. It is what the install line runs, from the files it downloaded, so an owner needs no source and no toolchain. `VP_AGAIN` replaces `install/broker.sh` in the hints it prints.

Run it as a user with sudo, not as root: it builds patched iron-proxy (`iron-proxy/build.sh`, rebuilt only when the pinned tag, build number or patches change) and every `vp` build (`build-dist.sh`) as you, then installs as root. On macOS it hands over to `broker-macos.sh` with the same arguments. Besides the table in "On Linux", it writes `/etc/vp/iron-proxy.base.yaml` (the proxy template with absolute state paths and `tunnel_listen` on ADDR), `/etc/vp/backup.key` (the backups' private key, root 0400, until you move it into 1Password), `/etc/vp/backup` (the backup job's home and SSH key) and `vp-backup.service` with `vp-backup.timer`. Only the machine clients listed in `SHA256SUMS` go into `/usr/local/lib/vp/dist`: the broker's own build never reaches machines.

- **`--network`** is decided before any question. `auto` (the default) uses `tailscale ip -4` when Tailscale is installed and signed in (it also looks in `/usr/bin` when `tailscale` isn't on PATH). Without one it prints a hard warning and carries on: behind NAT with a terminal it asks whether machines are on the internet (the address `api.ipify.org` reports, or one typed in) or on this network; otherwise it picks the internet when it found a public address. `public` is `--no-tailnet`, `private` binds the address the default route uses over plain HTTP, `tailnet` refuses to go on without one, and `local` binds 127.0.0.1 only for a broker on the agents' own computer (`vp try`): no Tailscale, no owner sign-in, the CA copied to `/etc/vp/ca.crt`, and `vp run`, `up`, `enroll` and `list` run as the caller instead of as `vp`. The last line, `vp-setup: ok network=… broker=… warnings=…`, is for agents and scripts; `warnings` lists `no-tailnet`, `ports-unchecked` and `key-not-saved`, and on a Mac `firewall`, `firewall-block-all`, `no-answer-9094` and `no-answer-8080` (Mac specifics below).
- **`--store op|bws|vault|aws`** asks for that password manager's settings. A fresh install with a terminal offers the same menu; there is no way to give the broker a key directly. **`--yes`** skips the questions that have a default (the store menu and the network choice).
- **ADDR** defaults to the address `--network` found. The owner page binds only loopback or a tailnet address (`100.64.0.0/10`): behind `tailscale serve` on loopback, without Tailscale HTTPS on ADDR when it is a tailnet address, else on loopback with the owner token only. The management API and metrics always stay on loopback.
- **`--no-tailnet`** is for a broker that machines reach over the internet, with no tailnet or WireGuard. It needs `--ip` (the public address). Without it, `broker.sh` (and `broker-macos.sh`) refuses a public ADDR. It makes a P-256 certificate for ADDR, signed by the broker's CA, in `/var/lib/vp/tls`, and sets `VP_TLS_CERT`, `VP_TLS_KEY`, `IRON_PROXY_TUNNEL_TLS_CERT`, `IRON_PROXY_TUNNEL_TLS_KEY` and `VP_BROKER=https://ADDR:9094` in `broker.env`: the proxy (8080) and the machine endpoint (9094) then take TLS only. Add machines with `vp machine add NAME any`, so the token alone identifies them; the install line it prints pins the certificate's key. When ADDR isn't on any of the machine's interfaces, as on clouds that put the public IP behind NAT (AWS EC2, GCP, boxd), the proxy and the machine endpoint listen on the address the default route uses instead (`VP_ADDR` in `broker.env`); the certificate, `VP_BROKER` and the install line keep ADDR, so forward TCP 8080 and 9094 from ADDR to it. The installer also prints a line to upgrade or reinstall VP with the machine's token. On an https broker it pins the same key instead of naming `/etc/vp/ca.crt`, so it still works on a computer rebuilt with only the home directory kept, as hosted sandboxes such as Grok Bot and OpenBot do. The owner page stays on loopback with the owner token (reach it over SSH). See "No tailnet" in crates/vp/README.md.
- **`--public-port PORT`** and **`--public-proxy-port PORT`** (Linux, with `--no-tailnet`) are for a NAT that also remaps ports, as boxd's raw forwards do (`boxd machine proxy add --vm NAME --port 9094 --raw` picks its own public port). They name the public ports that reach the machine endpoint (9094) and the proxy (8080), defaults 9094 and 8080. `broker.env` gets `VP_BROKER=https://ADDR:PORT` and `VP_PROXY=https://ADDR:PROXY PORT`, so `vp machine add` prints the public line and the installer the broker serves points machines at the public proxy. Behind a forward that shows the broker one address for every caller, as boxd's do, every machine shares the per-address connection caps (crates/vp/README.md).
- **LOGIN** (`VP_OWNER`) defaults to the value already in `broker.env`, else the login the broker runs as. A tagged node belongs to its tag and has no login, so a tagged broker needs `--owner`. On a fresh broker `broker.env` doesn't exist yet; reading it is allowed to fail, because under `pipefail` that failure would otherwise end the script silently.
- **`--store`** asks for one password manager's settings and writes them to `broker.env`: `op` (1Password service account token and vault), `bws` (Bitwarden access token, project ID, server URL), `vault` (address, token, KV mount, namespace) or `aws` (region, and an access key pair unless the broker has an instance role). A fresh install with a terminal offers the choice; a later run keeps `broker.env` as it is unless `--store` asks again. An environment variable of the same name (`VAULT_TOKEN=… install/broker.sh --store vault`) is used instead of asking. Later, the owner page's Broker tab moves every secret and OAuth connection into another 1Password vault or to another connected password manager (`vp store switch` does the same on the broker). A vault set here in `broker.env` is changed by running this again with `--store op`, which moves nothing: switch to 1Password on the Broker tab afterwards to move what is still in the old vault.
- **URL** (`VP_UI_URL`) is the owner page as the owner opens it, where agents' grant links point. It defaults to the `tailscale serve` URL, else `http://ADDR:9095` when ADDR is a tailnet address; on loopback there is none. `broker.sh` never replaces another app already served on port 443.
- `broker.env` keeps everything except `VP_ADDR`, `VP_UI_ADDR`, `VP_OWNER`, `VP_UI_URL` and the `--no-tailnet` settings, which are rewritten on every run. The CA, management token, backup SSH key and backup key pair are made once and kept.
- The backup job's SSH config (passed by `vp backup run` with `-F`) uses absolute paths, since ssh's `~` would be the `vp` user's home, `/var/lib/vp`. It runs in batch mode and trusts a new host on first use (`StrictHostKeyChecking accept-new`), since targets are tailnet peers.

The systemd units, and why they look as they do:

- `Restart=always` with `StartLimitIntervalSec=0`: the listeners bind the tailnet address, which tailscaled may bring up only after boot, so the services retry until it exists.
- `LimitCORE=0` and the sandboxing (`NoNewPrivileges`, no capabilities, no kernel or device access, `UMask=0077`): a core dump would hold secrets.
- `vp-proxy.service` runs `vp apply` first (`ExecStartPre`) to render the config from the current grants. iron-proxy's JSON log is the audit log; `vp log` writes `audit.log` and `vp.log` and rotates them at `VP_LOG_MAX` (64M), keeping `VP_LOG_KEEP` (10) files.
- `vp-backup.service` appends its few lines to `vp.log` through `sh` as the `vp` user, not with systemd's `append:`, which would create `vp.log` as root before `vp serve` does, so `vp serve`'s `vp log` could never write it. Its `UMask=0077` keeps `vp.log` private if it is first. `vp log` counts only its own bytes, so these lines only make a rotation come that much later. A failed run fails the unit and shows on the owner page.
- Older installs had `vp-backup.path`, a backup after each OAuth renewal while `oauth.tsv` held the refresh token. Tokens now live in 1Password, so `broker.sh` removes it.

### broker-macos.sh (Mac)

```sh
install/broker.sh [--ip ADDR] [--owner LOGIN] [--ui-url URL] [--store op|bws|vault|aws] [--op-token] [--op-vault NAME]
                 [--stay-awake | --allow-sleep] [--dist DIR] [--no-open]
install/broker.sh --uninstall [--purge]
```

`--ip`, `--no-tailnet`, `--owner` and `--ui-url` work as on Linux. With `--no-tailnet`, the certificate goes in `/var/lib/vp/tls` (owned by `_vp`) and the TLS settings in `broker.env`, which the launchd services read; like `broker.sh`, it refuses a public `--ip` without it. The certificate is made with the system's LibreSSL and kept across re-runs while it still names ADDR, so the key machines pin stays the same. `--op-token` asks for the 1Password service account token again (`OP_SERVICE_ACCOUNT_TOKEN` in the environment skips the question), `--op-vault` sets `VP_OP_VAULT`, `--stay-awake`/`--allow-sleep` is kept across re-runs, `--dist DIR` installs from DIR instead of the GitHub release (`VP_RELEASE_REPO` names another repository for the release), `--no-open` doesn't open the owner page, and `--purge` (only with `--uninstall`) also erases state, backups and the `_vp` user. Run it as yourself, an admin, not as root. Besides the table in "On a Mac", it installs `/usr/local/lib/vp/launch` (the launchd entry point), `/usr/local/lib/vp/broker-macos.sh` (a copy, so `--uninstall` works without a checkout) and the same template, backup key and backup home as on Linux.

Mac specifics:

- It works from `/`, because `_vp` can't read your home and `sudo -u _vp` would complain about the working directory.
- The Tailscale CLI is run as you first, since the Mac App Store and standalone app answer only the logged-in user, and as root otherwise, since Homebrew's tailscaled may want root for `serve`. The app answers as a CLI when run with arguments; its "Install CLI" adds `/usr/local/bin/tailscale`.
- macOS has no `jq` or `python3` by default, so `broker-macos.sh` reads JSON with `osascript -l JavaScript`.
- The services are stopped before the binaries are replaced.
- **The application firewall.** With the macOS firewall on and "Automatically allow downloaded signed software" off, a program not on its list gets its incoming connections held: the TCP handshake completes, then nothing arrives, because the firewall waits for an answer to a prompt that a launchd service never shows. Restarting doesn't help. So the installer allows `/usr/local/lib/vp/vp` (port 9094) and `/usr/local/lib/vp/iron-proxy` (port 8080) on every run, whether the firewall is on or not: it removes their rules and adds them again (`socketfilterfw --add`, `--unblockapp`), then checks `--listapps` and warns `firewall` if one is missing. Updates install to the same paths and run the installer, so the rules follow them; `--uninstall` removes them. It warns `firewall-block-all` when "Block all incoming connections" is on, which no rule overrides. Not with `--network local`, since the firewall leaves loopback alone.
- **Signing identifiers.** The firewall matches a listed program by its code-signing identifier as well as its path. Unsigned release builds are ad-hoc signed by their linkers as `vp` and `a.out` (Go's name for every binary it links), so a rule for iron-proxy would let any ad-hoc Go program through, and any such program already allowed would let iron-proxy through. Before adding the rules the installer re-signs ad-hoc builds with the identifiers the Developer ID builds have, `com.gregthegreek.vp.broker` and `com.gregthegreek.vp.iron-proxy` (`codesign -f -s - -i`, after the checksums are checked). Developer ID builds are left as they are.
- **A port that accepts but never answers.** After the services start, the installer sends a request to ports 9094 and 8080 on the address they listen on and warns `no-answer-9094` or `no-answer-8080` with the firewall commands when one connects but gets no reply in 10 seconds. It warns and carries on rather than failing, so the summary and the backup key are still printed. The firewall holds connections the Mac makes to its own tailnet address too, so the check sees what remote machines see; `vp check` does the same.
- **`vp` without a password.** `vp --help` (and `-h`, `help`) runs as you, without sudo. `/etc/sudoers.d/vp` lets admins run `vp check`, `vp check --json`, `vp version` and `vp update status` with no password, so they work from scripts and agents without a terminal. Everything else still asks for sudo.
- The owner's `/usr/local/bin/vp` runs as `_vp`, except that `vp machine import` without a FILE or `-` reads `tailscale status` as you (which every Mac variant answers) and passes it on stdin. `--uninstall` removes that file only if it mentions `install/broker`.
- launchd starts `launch` as root so it can read `broker.env`; it then runs the service as `_vp`. `launch`'s own errors go to `/var/log/vp-launch.log`; the services log as on Linux. `launch` reads `broker.env` with `sh`, so it is `KEY=value` with values containing spaces quoted.

Set `VP_INSTALLER=pkg` to run it from the signed Mac installer's postinstall: it runs as root with no terminal, asks nothing and opens nothing (as `--yes`), and when there is no connected tailnet it installs for this Mac alone (`--network local`, saved for updates) instead of picking a public or private address. The postinstall then opens `http://$VP_UI_ADDR:9095/setup#token=…`, the owner page's guided setup (crates/vp/README.md, "Guided setup"). Re-running the installer later from the install line, with Tailscale connected, moves the broker onto the tailnet.

### get.sh (the install line)

`https://vp.gregthegreek.com/install` answers with a redirect to `install/get.sh` on `main`, so the script runs from `main` and installs the newest signed release. Keep `-fsSL`: `-f` makes curl fail on an error page instead of piping it into `sh`, and `-L` follows the redirect. Environment: `VP_VERSION` (a release instead of the newest), `VP_RELEASE_REPO` (another repository) and `VP_RELEASE_SITE` (another release site with GitHub's `latest/download/` and `download/vX.Y.Z/` layout; plain HTTP only on loopback, for tests). It downloads the machine clients and this computer's broker build and iron-proxy, and passes the release keys, the site and the manifest to the installer (`VP_UPDATE_PIN`, `VP_UPDATE_SITE`, `VP_UPDATE_MANIFEST`), which keeps them in `/etc/vp/update/` for `update.sh`. Piped into `sh`, its stdin is the script itself, so the installer's questions are read from `/dev/tty`.

### build-dist.sh

```sh
install/build-dist.sh [OUT]      # OUT defaults to target/dist
```

It writes `OUT/vp-PLATFORM` (the machine client, the `vp-machine` binary), `OUT/vp-broker-PLATFORM` (the broker's full `vp`) and `OUT/SHA256SUMS` (the machine clients only: what the broker serves and installers check). PLATFORM is `linux-x86_64` and `linux-aarch64` (static, musl), `darwin-arm64` (macOS 11+, ad-hoc signed by the linker) and `darwin-x86_64` (macOS 10.12+). It runs on Linux x86_64 or aarch64 and needs `curl`, `xz` and `python3`. The pinned Rust (through rustup, leaving the default toolchain alone), zig (checksum-checked) and cargo-zigbuild go in `~/.cache/vp-build`, with the build log; the builds use their own target directory, `target/dist-build`. Rust embeds the paths of dependency sources in panic messages, so `RUSTFLAGS` remaps the cargo home to `/cargo` and the checkout to `/vp`: the same commit builds the same bytes whatever the home directory or checkout path (before 0.4.0, a build under another `$HOME` differed).

The builds are byte-identical on any Linux machine and in any directory, with one fix-up: zig's Mach-O linker derives `LC_UUID` from paths in its cache (under `$HOME`), so the UUID differs between machines while every other byte matches. For each darwin binary, the script zeroes the UUID, sets it to the SHA-256 of the binary up to the code signature (as an RFC 4122 version-3-style UUID), and then recomputes the page hashes of the linker's ad-hoc signature. Only arm64 binaries are signed; x86_64 ones need only the UUID.

### machine.sh

The broker serves it at `/v1/install` with its address, `SHA256SUMS` and the caller's code or token filled in. It needs `curl` and `sudo` (or root). The proxy defaults to the broker's `VP_PROXY` when it sets one (`broker.sh --public-proxy-port`), else the broker's host on port 8080. `VP_BROKER`, `VP_PROXY`, `VP_CA` override the broker, proxy and CA, both for the script and in the installed `/usr/local/bin/vp`. `VP_ENROLL` overrides the code or token and `VP_TOKEN_FILE` the token's path (default `${XDG_CONFIG_HOME:-~/.config}/vp/token`). A `vpe_` code is traded with `vp enroll`; a `vpm_` token (an upgrade) is kept. The block in `~/.claude/CLAUDE.md`, `~/.codex/AGENTS.md` and `~/.config/amp/AGENTS.md` is replaced on every run; a symlink there is followed (both may share one file, which then gets one block), and a dangling one is replaced by a file of its own. The final check requests `https://pypi.org/simple/` through the proxy, because pypi.org is always on the allowlist, so it proves TLS through the installed CA.
