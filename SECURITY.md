# Security

vp holds the keys to your accounts, so a bug in it can hand a key to the wrong program. We treat those bugs first.

## Reporting a vulnerability

Don't open a public issue. [Report it privately on GitHub](https://github.com/GregTheGreek/VP/security/advisories/new). Say what you ran, what you saw and how to reproduce it; never send a real key. You'll get an answer within two working days.

## How fixes reach you

1. The fix lands in one commit with its release, marked **Security** in [CHANGELOG.md](CHANGELOG.md), with what was exposed and who is affected.
2. The release shows on GitHub (Watch → Custom → Releases), with a security advisory when one applies.
3. You upgrade the broker by running its install line again, then each machine with the line it printed. [Getting started](docs/getting-started.md#upgrading-and-security-fixes) has both. `vp version` shows what each machine runs.

If a fix needs more than an upgrade, such as rotating a key at its provider, the changelog entry says so.

## The release key

Every release is signed with one key. Its fingerprint is:

```
SHA256:q/GEAEZ4GIzNgE1SlEs3Oa2n1Xv9zKwKD4U+nUviZ6k
```

A broker keeps the key it was installed with and accepts updates signed by that key only. To check yours, run `ssh-keygen -lf /etc/vp/update/release.pub` on the broker and compare. The install line carries the key (`release_key` in [install/get.sh](install/get.sh)) and installs only a release whose manifest that key signed. Compare the fingerprint after a first install and after running the install line again: if it differs from the one above, stop using that broker and report it.

## Checking that the maintainer signed a release

The release key above is held by the release job. Each release is also a git tag `vX.Y.Z` that the maintainer, Gregory Markou, signs by hand, with one of two hardware keys (YubiKeys) that sign only when touched. Their public keys are in [release/allowed_signers](release/allowed_signers) and their fingerprints are:

```
SHA256:U/ovhcpZrWYPP+9+O2TFeO9RYH5Qpk/f5Ej4QNt8aUw
SHA256:mitghzBcmuWvcb64lp+zSDOhm7qhYaJD/Cv0re8XISk
```

The release workflow publishes a release only when one of them signed its tag. To check a release yourself, with git and OpenSSH 8.2 or later:

```sh
git clone https://github.com/GregTheGreek/VP vp && cd vp
awk '{ print $3, $4 }' release/allowed_signers | ssh-keygen -lf -
git -c gpg.format=ssh -c gpg.ssh.allowedSignersFile="$PWD/release/allowed_signers" verify-tag vX.Y.Z
git rev-parse 'vX.Y.Z^{commit}'
curl -fsSL https://github.com/GregTheGreek/VP/releases/download/vX.Y.Z/manifest | grep -E '^(commit|version) '
```

Compare the two fingerprints with the ones above. `Good "git" signature` means a touched YubiKey signed that tag. The commit it names and its version must match the `commit` and `version` lines of the release's manifest. The tag signs the source commit, not the built files: the files are tied to it by the release key's signature over the manifest, which lists the SHA-256 of each one. The builds are reproducible, so `install/release.sh --no-upload` on Linux at that commit gives the checksums in `install/broker-builds.sha256` ([release/README.md](release/README.md)).

## What vp protects, and what it doesn't

- A machine never holds a real key: only placeholders, which work only from that machine, with its token, through the broker's proxy, within the grant's rules.
- The broker holds everything. Anyone who controls the broker's machine, or your password manager, controls your keys. Keep the broker on a machine of its own, and keep other people and programs off it.
- Passthrough grants hand the real value to the program on purpose; prefer proxy grants.

What has been checked, and what hasn't yet, is in [tests/README.md](tests/README.md) and [fuzz/README.md](fuzz/README.md).
