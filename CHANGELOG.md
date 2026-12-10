# Changelog

Each release names its version (`vp version` on the broker and on every machine) and the build key of its binaries (`broker-<key>` in `vp update`, and the `key` line of the release's `manifest`). Entries marked **Security** fix a way a key could reach someone it shouldn't; install those the same day (see [SECURITY.md](SECURITY.md)). To upgrade, run the broker's install line again, then the install line on each machine ([Getting started](docs/getting-started.md#upgrading-and-security-fixes)).

**What stays compatible:** the broker's state (`/var/lib/vp`, `/etc/vp/broker.env`), backups, machine tokens and the machine protocol keep working across upgrades; a broker upgrade never needs machines re-enrolled. A machine running an older client keeps working with a newer broker until you re-run its install line. Anything that breaks this gets a **Breaking** entry with the steps to take. Downgrading is not supported.

## Unreleased

- `vp restart [proxy|serve|all]` restarts the broker's services, so they read `/etc/vp/broker.env` again, then runs `vp check`. The Broker tab of the owner page has Restart broker too, which needs no shell, comes back by itself, and is recorded in `vp audit`. The tab also says when `broker.env` changed since the broker started.
- On the broker, `vp op list`, `vp store list`, `vp store switch` and `vp check` see the password manager the installer set: the `vp` command now loads the store settings from `broker.env`. They used to say 1Password was not connected.
- `vp check` checks each connected password manager and says what fails, such as its command-line tool missing. Installing the tool later needs no restart: the broker tries again within a minute.
- The hint `sudo launchctl kickstart -k system/vp.proxy system/vp.serve` restarted only the proxy. VP now says `vp restart`.

## 0.1.0, 2026-12-09

The first public release. Earlier versions went to a closed group of testers from a private site; their history is not carried over.

- **Open source.** VP is licensed under Apache-2.0 ([LICENSE](LICENSE), [NOTICE](NOTICE)).
- **Breaking: install again.** Releases are now GitHub releases of this repository. The install line is `curl -fsSL https://raw.githubusercontent.com/GregTheGreek/VP/main/install/get.sh | sh`, on a Mac or on Linux, with no token and no account. A broker installed from the tester site doesn't find these releases: run the new install line on it once. Its state, grants, machines and tokens are kept.
- **Releases you can check.** The maintainer signs each release's manifest by hand with a hardware key (a YubiKey). `install/get.sh` carries the public keys, and no signing key is stored in GitHub ([SECURITY.md](SECURITY.md)).
- **Breaking:** beta diagnostics are removed. The broker and the machine client send no diagnostics, `vp diagnostics` no longer exists, and the setup page no longer asks about it. `vp diagnostics supervise` is now `vp supervise`; the installers write the new name.
- Automatic updates (`vp update on`) need no token or update key.
