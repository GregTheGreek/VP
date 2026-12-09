# Releases

How code goes from `main` to a release that the install line serves: shipping, the release key, the signed release tag, the release workflow, the signed manifest and the signed Mac installer. This is maintainer material; [AGENTS.md](../AGENTS.md#releases) has the short version, and [`../install/README.md`](../install/README.md) is for broker owners. Commands are run from the repository root.

## Shipping

Changes reach `main` by a merged pull request or a maintainer's push. There is no pre-push gate: CI checks each push, and whoever breaks it fixes it. Keep each change small enough to test and to revert on its own.

**`release/ship.sh`** fetches, rebases and pushes; on a rejected push it rebases and tries again (`--tries`, default 3). `git push` after a rebase does the same.

**`release/ship.sh --key`** prepares a release. The release key is built once per release, not per commit: the build takes many minutes. `--key` builds the key of HEAD's build inputs, commits `install/broker-builds.sha256` and `THIRD_PARTY_NOTICES` on top and pushes. Between releases the committed key is older than `main`: `install/get.sh` installs the newest release, and `broker-macos.sh` from a checkout asks for a release tag or `--dist`.

- `--local` (the default on Linux) builds the key with `install/release.sh --no-upload`.
- `--remote` (the default elsewhere, such as macOS, where `build-dist.sh` doesn't run) force-pushes HEAD to `gate/<branch>-<sha>`. `.github/workflows/gate.yml` (the `release-key` workflow) builds the key on a GitHub-hosted runner and uploads it as the `release-key` artifact. `ship.sh` waits with `gh run watch`, commits the key, deletes the branch and pushes. It needs `gh`, signed in, and push access.
- `--no-push` stops with the key committed and leaves `main` alone.

## The release tag

**Releases are tags signed with a YubiKey.** `release/tag-release.sh vX.Y.Z [1|2]` refuses a HEAD whose committed release key doesn't match its build inputs (run `release/ship.sh --key` first) and a tag that isn't `v` plus the version in `Cargo.toml`. It then signs the tag with the release YubiKey (key file `~/.ssh/vp-release-tag-1` or `-2`; it asks for a touch), and `git push origin vX.Y.Z` releases it. Signing needs an OpenSSH with security-key support; on macOS that is Homebrew's (`brew install openssh`, then `brew unlink openssh` so the system `ssh` stays the default: Homebrew's rejects `UseKeychain` and has no Keychain access); the script calls it by its full path.

**The keys that may sign.** [`allowed_signers`](allowed_signers) lists the release YubiKeys' public keys, in OpenSSH's allowed-signers format with the `git` namespace. The same keys sign the manifest, so `release_keys` in `install/get.sh` lists them too, and `install/publish.sh` refuses to stage a release when the two lists differ. To enroll another YubiKey, make a key with `ssh-keygen -t ed25519-sk`, add its public key to `allowed_signers` as `NAME namespaces="git" KEY` and to `release_keys`, then add its fingerprint to [SECURITY.md](../SECURITY.md). A broker installed before keeps the keys it has until its owner runs the install line again.

**The whole release, in order:**

1. `release/ship.sh --key`
2. `release/tag-release.sh vX.Y.Z`, then `git push origin vX.Y.Z` (first touch)
3. approve the `publish` job when the release workflow asks
4. `release/sign-release.sh vX.Y.Z` when the workflow has staged the draft (second touch)

## The release workflow

Pushing a `vX.Y.Z` tag starts `.github/workflows/release.yml`, on GitHub-hosted runners.

1. **`build`** fetches the tag and refuses it unless it is annotated, a key in `release/allowed_signers` signed it, its commit is on `main`, it names the version in `Cargo.toml` and the commit carries the release key of its build inputs. It runs `tests/gate.sh --full` (or takes the gate push CI already passed on that commit, see below), then `install/release.sh` builds the binaries and uploads them as the prerelease `broker-<key>`. It restores no build cache.
2. **`publish`** runs in the `release` environment. `install/publish.sh` stages the release: it signs and notarizes the Mac builds and the Mac installer and writes the manifest, unsigned. `gh release create vX.Y.Z --verify-tag --draft` then uploads the staged files as a draft release. A draft is not served: the install line and every broker's update check still get the release before it.

**Signing and publishing.** `release/sign-release.sh vX.Y.Z [1|2]` is the last step, on the maintainer's computer. It downloads `manifest.unsigned` from the draft and refuses to sign unless the manifest names the tag's version, commit and release key, every script and licence in it is the file the tag's commit holds, and every Linux build has the checksum committed in `install/broker-builds.sha256`. A darwin build may differ, because Apple signing changes it; the script names those, and `install/macho-unsigned.py` compares one with its reproducible build. It then signs the manifest with the release YubiKey (it asks for a touch), checks the signature against `release_keys` in the tag's `install/get.sh`, uploads `manifest`, deletes `manifest.unsigned` and publishes the draft as the latest release. From that moment the install line and every broker's update check get it. It needs `gh`, signed in, and the OpenSSH that `tag-release.sh` uses.

**What protects a release.** No signing key is stored in GitHub: the release keys are the YubiKeys, and each signature needs a touch. A tag carries its own copy of the workflow and of `allowed_signers`, so these settings back it up:

- Environment `release`: the maintainer as its only required reviewer, and deployment limited to `v*` tags. It holds the Apple signing secrets and gates the job that may write a release.
- A tag ruleset on `v*`: only the maintainer may create, update or delete those tags.
- A branch ruleset on `main`: no force pushes or deletions.
- Actions settings: workflows from fork pull requests need approval, and the default `GITHUB_TOKEN` is read-only.

An agent, a stolen push credential or someone who controls the GitHub account can't put code on a broker: they can change a release's files, but the install line and the updater install only files that a manifest signed by a release YubiKey lists. They can still change `install/get.sh` on `main` for someone who runs the install line for the first time.

## The release gate

Run `tests/gate.sh --full` on the exact commit before any release upload; the fast `push-gate` job is never a substitute. Push CI runs it as the `release-gate` job on each pushed commit that carries the release key of its build inputs, after `push-gate` passes. **`release/gate-passed.sh COMMIT`** prints the push CI run whose `release-gate` job passed on that exact commit and exits 0, or exits 1; it waits while such a job is running (up to `VP_GATE_WAIT` seconds, default 2700). The `release` workflow uses it to skip a gate that already passed, so a tag pushed after the job is green goes straight to the upload. It reads only GitHub's record of a push to `main`.

## release.sh and broker-builds.sha256

```sh
install/release.sh [--no-upload]
```

Run it on Linux x86_64 or aarch64 with the build inputs committed: the release is keyed by HEAD. It writes `target/broker-builds/` (`vp-PLATFORM` and `vp-broker-PLATFORM` from `build-dist.sh`, `iron-proxy-{darwin,linux}-*` cross-built by `iron-proxy/build.sh`), `install/broker-builds.sha256` and `THIRD_PARTY_NOTICES` (from `install/notices.py`: the licences of iron-proxy and of every Go module in the shipped iron-proxy binary, read from the Go module cache, and of the Go and Rust standard libraries and musl, read from the pinned toolchains), then uploads the files, `LICENSE` and `THIRD_PARTY_NOTICES` to the prerelease `broker-<key>` (replacing them if it exists). A checkout on a Mac installs from that prerelease.

`install/broker-builds.sha256` holds a `key <hash>` line, which `install/build-key.sh` computes: the first 12 hex digits of the SHA-256 of one `path mode blob` line for every file under the build inputs except Markdown (`*.md`), sorted by path, so a README edit leaves the key alone. `release.sh`, `release/tag-release.sh`, the release workflow's key check, `install/publish.sh` and `broker-macos.sh` all call it. It's followed by `sha256sum` lines. It is committed once per release, with `THIRD_PARTY_NOTICES`, by `release/ship.sh --key` (AGENTS.md, Releases); between releases `main` is ahead of it, and the tag script and the release workflow refuse a commit whose key doesn't match. Readers look up the `key` line and the lines by file name.

The builds are reproducible: `install/release.sh --no-upload` on any Linux x86_64 or aarch64 machine at the same commit gives the same checksums.

## publish.sh and the signed manifest

```sh
install/publish.sh OUT [DIST]
```

It stages HEAD's release in the empty directory `OUT`, as the flat set of files a GitHub release holds. It refuses unless HEAD's build inputs hash to the committed key. It takes the builds from `DIST` (default `target/broker-builds`) when their checksums match `install/broker-builds.sha256`, else it downloads the prerelease `broker-<key>`. It writes `OUT/manifest.unsigned` for `release/sign-release.sh`, and refuses when `release_keys` in `install/get.sh` and `release/allowed_signers` list different keys. With `VP_RELEASE_SIGNING_KEY_FILE` set to an OpenSSH private key that `release_keys` lists, it signs and writes `OUT/manifest` instead; the installer tests use that with a throwaway key.

**The manifest.** A release's `manifest` is a text file followed by its OpenSSH signature (`ssh-keygen -Y sign`, namespace `vp-release`):

```
vp-release-manifest 1
key <release key of the build inputs>
commit <the released commit>
published <unix seconds>
version <the version in Cargo.toml>
<sha256>  LICENSE
<sha256>  install/broker.sh
<sha256>  dist/vp-linux-x86_64
…
```

A release asset has the base name of its manifest path. `install/get.sh` and `install/update.sh` read `releases/latest/download/manifest` (or `releases/download/vX.Y.Z/manifest`), check the signature against the pinned release keys, then download each file they need from `releases/download/v<version>/` and check its SHA-256 against the manifest. A file GitHub serves that the manifest doesn't list with that checksum is never installed.

**What an install trusts.** The release YubiKeys for the files, and GitHub for the first copy of `install/get.sh`, which carries their public keys. After the first install a broker keeps the keys in `/etc/vp/update/release.pub` and accepts only releases one of them signed. The fingerprints are in [SECURITY.md](../SECURITY.md). Verifying a security-key signature needs OpenSSH 8.2 or later on the broker.

## Signed Mac installer

Each release also holds `vp-macos.pkg`, a macOS installer package, signed with a Developer ID Installer certificate, notarized and stapled, so Gatekeeper opens it from a browser download. It sits next to the install line, not instead of it.

What it does. One universal package for Apple silicon and Intel, macOS 11 or later, with no payload: its postinstall, run as root by Installer, holds the release (`install/broker-macos.sh`, `install/update.sh`, the proxy template, the licences and the signed binaries of both architectures plus the Linux machine clients). It runs `broker-macos.sh --dist … --yes` with `VP_INSTALLER=pkg`, which allows root, never prompts, and falls back to `--network local` without a connected tailnet. It sets `VP_UPDATE_PIN`, `VP_UPDATE_SITE` and `VP_UPDATE_MANIFEST` as `get.sh` does, so `/etc/vp/update/release.pub`, `site` and `installed` pin the release keys and signed releases keep updating the broker; it re-uses `/etc/vp/update/args` when the broker was installed before. The postinstall then opens `http://VP_UI_ADDR:9095/setup#token=…` in the signed-in user's browser, through a 0600 file with a redirect so the owner token never appears in a command line. Installer keeps no receipt, so removal is the usual `/usr/local/lib/vp/broker-macos.sh --uninstall`. Its output goes to `/var/log/install.log`.

How it's built. `install/publish.sh` calls `install/macos-release.sh` on the staged release before it writes the manifest. On Linux, with the pinned `rcodesign` (downloaded into `~/.cache/vp-build` and checked against its SHA-256), it:

1. signs the six darwin binaries (`vp-darwin-*`, `vp-broker-darwin-*`, `iron-proxy-darwin-*`) with the Developer ID Application certificate, the hardened runtime and Apple's timestamp;
2. checks each signed binary against its reproducible build with `install/macho-unsigned.py`, which drops the code signature, its load command and the `__LINKEDIT` sizes the signature changes, and refuses a difference anywhere else;
3. notarizes the six in one zip (a bare binary can't be stapled; Gatekeeper looks its ticket up online, and files installed by Installer or `curl` carry no quarantine anyway);
4. replaces their checksums in the release's copy of `install/broker-builds.sha256`, so the install line, updates and the package all install the signed binaries and check them as before;
5. builds `dist/vp-macos.pkg` with `install/macos-pkg.py` (a product archive written directly: xar, a gzipped odc cpio of the scripts, no Bom), signs it with the Developer ID Installer certificate, notarizes it and staples the ticket.

The signed manifest lists the package as `dist/vp-macos.pkg`; `get.sh` and `update.sh` ignore it. Signatures aren't reproducible, so the committed `install/broker-builds.sha256` keeps the reproducible checksums and a release's darwin checksums differ from it. To check a released binary against the source, build it with `install/release.sh --no-upload` and run `python3 install/macho-unsigned.py SIGNED target/broker-builds/NAME`: it exits 0 when the two differ only in their signatures.

The signing needs these, as environment variables (in the release workflow, secrets of the `release` environment):

| Variable | What |
| --- | --- |
| `VP_MACOS_APP_P12_B64` | Developer ID Application certificate with its private key, a `.p12`, base64 |
| `VP_MACOS_INSTALLER_P12_B64` | Developer ID Installer certificate with its private key, a `.p12`, base64 |
| `VP_MACOS_P12_PASSWORD` | the password of both `.p12` files |
| `VP_MACOS_NOTARY_ISSUER` | App Store Connect API key: issuer ID |
| `VP_MACOS_NOTARY_KEY_ID` | App Store Connect API key: key ID |
| `VP_MACOS_NOTARY_P8_B64` | App Store Connect API key: the `AuthKey_….p8`, base64 |

Without them, `publish.sh` refuses, unless `VP_MACOS_UNSIGNED=1` (in the workflow, the repository variable of that name) stages unsigned macOS binaries and an unsigned package, which Gatekeeper blocks when downloaded in a browser. `tests/installer/broker-macos-e2e.sh release DIST` stages an unsigned release, serves it locally and installs the package on a Mac.
