# Changelog

Each release names its version (`vp version` on the broker and on every machine) and the build key of its binaries (`broker-<key>` on the releases page and the `key` line of `install/broker-builds.sha256`). Entries marked **Security** fix a way a key could reach someone it shouldn't; install those the same day (see [SECURITY.md](SECURITY.md)). To upgrade, run the broker's install line again, then the install line on each machine ([Getting started](docs/getting-started.md#upgrading-and-security-fixes)).

**What stays compatible:** the broker's state (`/var/lib/vp`, `/etc/vp/broker.env`), backups, machine tokens and the machine protocol keep working across upgrades; a broker upgrade never needs machines re-enrolled. A machine running an older client keeps working with a newer broker until you re-run its install line. Anything that breaks this gets a **Breaking** entry with the steps to take. Downgrading is not supported.

## 0.1.0, unreleased

The first public release. Earlier versions went to a closed group of testers from a private site; their history is not carried over.

- **Open source.** vp is licensed under Apache-2.0 ([LICENSE](LICENSE), [NOTICE](NOTICE)).
- **Breaking: install again.** Releases are now GitHub releases of this repository. The install line is `curl -fsSL https://raw.githubusercontent.com/GregTheGreek/VP/main/install/get.sh | sh`, on a Mac or on Linux, with no token and no account. A broker installed from the tester site doesn't find these releases: run the new install line on it once. Its state, grants, machines and tokens are kept.
- **Releases you can check.** Each release has a manifest signed with the release key that `install/get.sh` carries, and a git tag signed with a release YubiKey listed in `release/allowed_signers` ([SECURITY.md](SECURITY.md)).
- **Breaking:** beta diagnostics are removed. The broker and the machine client send no diagnostics, `vp diagnostics` no longer exists, and the setup page no longer asks about it. `vp diagnostics supervise` is now `vp supervise`; the installers write the new name.
- Automatic updates (`vp update on`) need no token or update key.
