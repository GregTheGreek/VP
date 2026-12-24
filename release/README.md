# Releases

How code goes from `main` to a release that the install line serves: the tag, the release workflow, the signed manifest and the signed Mac installer. This is maintainer material; [AGENTS.md](../AGENTS.md#releases) has the short version, and [`../install/README.md`](../install/README.md) is for broker owners. Commands are run from the repository root.

## A release, in order

1. `release/tag-release.sh vX.Y.Z` on up-to-date `main`. It tags HEAD and pushes the tag.
2. `release/sign-release.sh vX.Y.Z` when the workflow has staged the draft. It asks for one touch of the release YubiKey and publishes.

Nothing is prepared or committed before a release. Set the version in `Cargo.toml` and write the changelog entry in an ordinary change first.

## The release tag

`release/tag-release.sh vX.Y.Z` refuses a tag that isn't `v` plus the version in `Cargo.toml`, a working tree with changes, and a HEAD that isn't `origin/main`. It then makes an annotated tag and pushes it. The tag is not signed: what users trust is the manifest's signature, and a tag by itself only makes a draft.

## The release workflow

Pushing a `vX.Y.Z` tag starts `.github/workflows/release.yml`, on GitHub-hosted runners.

1. **`build`** refuses the tag unless its commit is on `main` and it names the version in `Cargo.toml`. It runs `tests/gate.sh --full`, then `install/release.sh` builds the binaries, and it passes them to the next job as the `broker-builds` artifact. It restores no build cache, so nothing an earlier job saved can reach a release.
2. **`publish`** runs in the `release` environment. `install/publish.sh` stages the release: it signs and notarizes the Mac builds and the Mac installer and writes the manifest, unsigned. `gh release create vX.Y.Z --verify-tag --draft` then uploads the staged files as a draft release. A draft is not served: the install line and every broker's update check still get the release before it.

**Signing and publishing.** `release/sign-release.sh vX.Y.Z [1|2]` is the last step, on the maintainer's computer. It downloads `manifest.unsigned` from the draft and refuses to sign unless the manifest names the version, the commit of your local tag and the build key of that commit's build inputs, every installer script and the licence in it is the file that commit holds, and it lists nothing but release files. It then signs the manifest with the release YubiKey (key file `~/.ssh/vp-release-tag-1` or `-2`; it asks for a touch), checks the signature against `release_keys` in the tag's `install/get.sh`, uploads `manifest`, deletes `manifest.unsigned` and publishes the draft as the latest release. From that moment the install line and every broker's update check get it. It needs `gh`, signed in, and an OpenSSH with security-key support; on macOS that is Homebrew's (`brew install openssh`, then `brew unlink openssh` so the system `ssh` stays the default: Homebrew's rejects `UseKeychain` and has no Keychain access); the script calls it by its full path.

**What the signature covers, and what it doesn't.** The script checks the installers against the commit, but it can't check the binaries: the release workflow built them, and the maintainer signs what it built. To check them, run `install/release.sh` on Linux at the tagged commit and compare `install/broker-builds.sha256` with the one in the draft before signing; the builds are reproducible (a darwin build that Apple signed differs, and `install/macho-unsigned.py` compares the two).

**The keys that may sign.** `release_keys` in `install/get.sh` lists the release YubiKeys' public keys, one per line. To enroll another YubiKey, make a key with `ssh-keygen -t ed25519-sk`, add its public key there, then add its fingerprint to [SECURITY.md](../SECURITY.md). A release carries its commit's `install/get.sh`, and a broker that updates to it pins the keys that file lists, so it learns a new key and drops a retired one. The update refuses a list without the key that signed the release, so a broker can't lose every key it trusts. Sign the first release after a change to `release_keys` with a key that was there before: brokers trust the new list only from then on, and a broker that skips that release needs the install line again.

**What protects a release.** No signing key is stored in GitHub: the release keys are the YubiKeys, and each signature needs a touch. These settings back that up:

- Environment `release`: deployment limited to `v*` tags, with no required reviewer, because only the maintainer can push such a tag and a staged draft serves nobody until it is signed. It holds the Apple signing secrets and gates the job that may write a release.
- A tag ruleset on `v*`: only the maintainer may create, update or delete those tags.
- A branch ruleset on `main`: no force pushes or deletions.
- Actions settings: workflows from fork pull requests need approval, and the default `GITHUB_TOKEN` is read-only.

An agent, a stolen push credential or someone who controls the GitHub account can't put code on a broker by changing a release: the install line and the updater install only files that a manifest signed by a release YubiKey lists. Two limits: they can change `install/get.sh` on `main` for someone who runs the install line for the first time, and a release workflow that was tampered with can build a bad binary, which only the rebuild above shows.

## release.sh and the build key

```sh
install/release.sh
```

Run it on Linux x86_64 or aarch64 with the build inputs committed. It writes `target/broker-builds/` (`vp-PLATFORM` and `vp-broker-PLATFORM` from `build-dist.sh`, `iron-proxy-{darwin,linux}-*` cross-built by `iron-proxy/build.sh`), `install/broker-builds.sha256` (not committed) and `THIRD_PARTY_NOTICES` (from `install/notices.py`: the licences of iron-proxy and of every Go module in the shipped iron-proxy binary, read from the Go module cache, and of the Go and Rust standard libraries and musl, read from the pinned toolchains). It uploads nothing.

`install/broker-builds.sha256` holds a `key <hash>` line followed by `sha256sum` lines. `install/build-key.sh` computes the key: the first 12 hex digits of the SHA-256 of one `path mode blob` line for every file under the build inputs (the `inputs=(` line of `install/release.sh`) except Markdown (`*.md`), sorted by path, so a README edit leaves the key alone. The key names a build: the manifest carries it, and a broker shows it as `broker-<key>` in `vp update`. The installers check every build against this file before they install it (`--dist`).

The builds are reproducible: `install/release.sh` on any Linux x86_64 or aarch64 machine at the same commit gives the same checksums.

## publish.sh and the signed manifest

```sh
install/publish.sh OUT [DIST]
```

It stages HEAD's release in the empty directory `OUT`, as the flat set of files a GitHub release holds. It takes the builds from `DIST` (default `target/broker-builds`) and refuses unless `install/broker-builds.sha256` is the build of HEAD and every build matches it: run `install/release.sh` first. It writes `OUT/manifest.unsigned` for `release/sign-release.sh`. With `VP_RELEASE_SIGNING_KEY_FILE` set to an OpenSSH private key that `release_keys` lists, it signs and writes `OUT/manifest` instead; the installer tests use that with a throwaway key.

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

**What an install trusts.** The release YubiKeys for the files, and GitHub and the `vp-testers` Cloudflare Worker for the first copy of `install/get.sh`, which carries their public keys: `https://vp.gregthegreek.com/install` redirects to `install/get.sh` on `main`. To skip the Worker, fetch `https://raw.githubusercontent.com/GregTheGreek/VP/main/install/get.sh` directly. After the first install a broker keeps the keys in `/etc/vp/update/release.pub` and accepts only releases one of them signed. The fingerprints are in [SECURITY.md](../SECURITY.md). Verifying a security-key signature needs OpenSSH 8.2 or later on the broker.

## Signed Mac installer

Each release also holds `vp-macos.pkg`, a macOS installer package, signed with a Developer ID Installer certificate, notarized and stapled, so Gatekeeper opens it from a browser download. It sits next to the install line, not instead of it.

What it does. One universal package for Apple silicon and Intel, macOS 11 or later, with no payload: its postinstall, run as root by Installer, holds the release (`install/broker-macos.sh`, `install/update.sh`, the proxy template, the licences and the signed binaries of both architectures plus the Linux machine clients). It runs `broker-macos.sh --dist … --yes` with `VP_INSTALLER=pkg`, which allows root, never prompts, and falls back to `--network local` without a connected tailnet. It sets `VP_UPDATE_PIN`, `VP_UPDATE_SITE` and `VP_UPDATE_MANIFEST` as `get.sh` does, so `/etc/vp/update/release.pub`, `site` and `installed` pin the release keys and signed releases keep updating the broker; it re-uses `/etc/vp/update/args` when the broker was installed before. The postinstall then opens `http://VP_UI_ADDR:9095/setup#token=…` in the signed-in user's browser, through a 0600 file with a redirect so the owner token never appears in a command line. Installer keeps no receipt, so removal is the usual `/usr/local/lib/vp/broker-macos.sh --uninstall`. Its output goes to `/var/log/install.log`.

How it's built. `install/publish.sh` calls `install/macos-release.sh` on the staged release before it writes the manifest. On Linux, with the pinned `rcodesign` (downloaded into `~/.cache/vp-build` and checked against its SHA-256), it:

1. signs the six darwin binaries (`vp-darwin-*`, `vp-broker-darwin-*`, `iron-proxy-darwin-*`) with the Developer ID Application certificate, the hardened runtime and Apple's timestamp;
2. checks each signed binary against its reproducible build with `install/macho-unsigned.py`, which drops the code signature, its load command and the `__LINKEDIT` sizes the signature changes, and refuses a difference anywhere else;
3. notarizes the six in one zip (a bare binary can't be stapled; Gatekeeper looks its ticket up online, and files installed by Installer or `curl` carry no quarantine anyway);
4. replaces their checksums in the release's copy of `install/broker-builds.sha256`, so the install line, updates and the package all install the signed binaries and check them as before;
5. builds `dist/vp-macos.pkg` with `install/macos-pkg.py` (a product archive written directly: xar, a gzipped odc cpio of the scripts, no Bom), signs it with the Developer ID Installer certificate, notarizes it and staples the ticket.

The signed manifest lists the package as `dist/vp-macos.pkg`; `get.sh` and `update.sh` ignore it. Signatures aren't reproducible, so a release's darwin checksums differ from the reproducible ones. To check a released binary against the source, build it with `install/release.sh` and run `python3 install/macho-unsigned.py SIGNED target/broker-builds/NAME`: it exits 0 when the two differ only in their signatures.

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
