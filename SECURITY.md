# Security

VP holds the keys to your accounts, so a bug in it can hand a key to the wrong program. We treat those bugs first.

## Reporting a vulnerability

Don't open a public issue. [Report it privately on GitHub](https://github.com/GregTheGreek/VP/security/advisories/new). Say what you ran, what you saw and how to reproduce it; never send a real key. You'll get an answer within two working days.

## How fixes reach you

1. The fix lands in one commit with its release, marked **Security** in [CHANGELOG.md](CHANGELOG.md), with what was exposed and who is affected.
2. The release shows on GitHub (Watch → Custom → Releases), with a security advisory when one applies.
3. You upgrade the broker by running its install line again, then each machine with the line it printed. [Getting started](docs/getting-started.md#upgrading-and-security-fixes) has both. `vp version` shows what each machine runs.

If a fix needs more than an upgrade, such as rotating a key at its provider, the changelog entry says so.

## The release keys

The maintainer, Gregory Markou, signs every release by hand with one of two hardware keys (YubiKeys) that sign only when touched. No copy of a signing key exists outside them: not in GitHub, and not in a build job. Their fingerprints are:

```
SHA256:U/ovhcpZrWYPP+9+O2TFeO9RYH5Qpk/f5Ej4QNt8aUw
SHA256:mitghzBcmuWvcb64lp+zSDOhm7qhYaJD/Cv0re8XISk
```

One of them signs each release's **manifest**, which lists the SHA-256 of every released file. The install line carries the two public keys (`release_keys` in [install/get.sh](install/get.sh)) and installs only files that a manifest signed by one of them lists. A broker pins the keys it was installed with (`/etc/vp/update/release.pub`) and accepts updates signed by one of them only. Such an update replaces the pinned keys with the list that release carries, so a later release can add or retire a key.

To check a broker, run `ssh-keygen -lf /etc/vp/update/release.pub` on it and compare with the fingerprints above, after a first install, after an update and after running the install line again. If one differs, stop using that broker and report it.

## Checking a release yourself

With git, curl and OpenSSH 8.2 or later:

```sh
git clone https://github.com/GregTheGreek/VP vp && cd vp
curl -fsSL https://github.com/GregTheGreek/VP/releases/download/vX.Y.Z/manifest >manifest
grep -E '^(commit|version) ' manifest
git rev-parse 'vX.Y.Z^{commit}'
sed '/^-----BEGIN SSH SIGNATURE-----$/,$d' manifest >manifest.text
sed -n '/^-----BEGIN SSH SIGNATURE-----$/,$p' manifest >manifest.sig
sed -n "/^release_keys='/,/'\$/p" install/get.sh | sed "s/^release_keys='//; s/'\$//; s/^/vp-release /" >signers
cut -d' ' -f2-3 signers | ssh-keygen -lf -
ssh-keygen -Y verify -f signers -I vp-release -n vp-release -s manifest.sig <manifest.text
```

Compare the two fingerprints with the ones above. `Good "vp-release" signature` means a touched YubiKey signed that manifest. The commit the tag names must be the manifest's `commit` line. The release workflow built the files; the maintainer checks the installers against that commit before signing. The builds are reproducible, so `install/release.sh` on Linux at that commit gives the checksums in the release's `broker-builds.sha256` (for a darwin build that Apple signed, compare with `install/macho-unsigned.py`; see [release/README.md](release/README.md)).

## What VP protects, and what it doesn't

- A machine never holds a real key: only placeholders, which work only from that machine, with its token, through the broker's proxy, within the grant's rules.
- The broker holds everything. Anyone who controls the broker's machine, or your password manager, controls your keys. Keep the broker on a machine of its own, and keep other people and programs off it.
- Passthrough grants hand the real value to the program on purpose; prefer proxy grants.

What has been checked, and what hasn't yet, is in [tests/README.md](tests/README.md) and [fuzz/README.md](fuzz/README.md).
