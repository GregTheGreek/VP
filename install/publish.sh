#!/usr/bin/env bash
set -euo pipefail
repo=$(cd "$(dirname "$0")/.." && pwd)
usage="usage: install/publish.sh OUT [DIST]"
out=${1:?$usage}
mkdir -p "$out" && out=$(cd "$out" && pwd)
[[ -z $(ls -A "$out") ]] || { echo "$out is not empty" >&2; exit 1; }
sha() { if command -v sha256sum >/dev/null; then sha256sum "$@"; else shasum -a 256 "$@"; fi | cut -c1-64; }
slug=${VP_RELEASE_REPO:-GregTheGreek/VP}
site=${VP_RELEASE_SITE:-https://github.com/$slug/releases}

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
chmod 700 "$tmp"
key=$("$repo/install/build-key.sh")
dist=${2:-$repo/target/broker-builds}
sums=$repo/install/broker-builds.sha256
[[ -f $sums && $(awk '$1 == "key" { print $2 }' "$sums") == "$key" ]] ||
  { echo "$sums is not the build of HEAD ($key): run install/release.sh first" >&2; exit 1; }
mkdir -p "$tmp/install" "$tmp/dist"
for f in LICENSE install/get.sh install/broker.sh install/broker-macos.sh install/update.sh install/iron-proxy.base.yaml; do git -C "$repo" show "HEAD:$f" >"$tmp/$f"; done
cp "$sums" "$tmp/install/broker-builds.sha256"
if [[ -f $dist/THIRD_PARTY_NOTICES ]]; then cp "$dist/THIRD_PARTY_NOTICES" "$tmp/"; else git -C "$repo" show HEAD:THIRD_PARTY_NOTICES >"$tmp/THIRD_PARTY_NOTICES"; fi
for f in $(awk '$1 != "key" { print $2 }' "$sums"); do
  [[ -f $dist/$f && $(sha "$dist/$f") == $(awk -v f="$f" '$2 == f { print $1 }' "$sums") ]] ||
    { echo "$dist/$f doesn't match install/broker-builds.sha256; not publishing" >&2; exit 1; }
  cp "$dist/$f" "$tmp/dist/$f"
done

pinned=$(sed -n "/^release_keys='/,/'\$/p" "$repo/install/get.sh" | sed "s/^release_keys='//; s/'\$//")
[[ -n $pinned ]] || { echo "install/get.sh has no release_keys" >&2; exit 1; }
if [[ -n ${VP_RELEASE_SIGNING_KEY_FILE:-} ]]; then
  grep -qxF "$(ssh-keygen -y -f "$VP_RELEASE_SIGNING_KEY_FILE" | cut -d' ' -f1-2)" <<<"$pinned" ||
    { echo "the signing key isn't in release_keys in install/get.sh" >&2; exit 1; }
fi
published=$(date -u +%s)
version=$(git -C "$repo" show HEAD:Cargo.toml | sed -n 's/^version = "\(.*\)"$/\1/p' | head -1)
"$repo/install/macos-release.sh" "$tmp" "$key" "$published" "$version" "$site" "$pinned"
{
  echo "vp-release-manifest 1"
  echo "key $key"
  echo "commit $(git -C "$repo" rev-parse HEAD)"
  echo "published $published"
  echo "version $version"
  (cd "$tmp" && for f in LICENSE THIRD_PARTY_NOTICES install/* dist/*; do echo "$(sha "$f")  $f"; done)
} >"$tmp/manifest"
cp "$tmp/LICENSE" "$tmp/THIRD_PARTY_NOTICES" "$tmp"/install/* "$tmp"/dist/* "$out/"
staged="staged vp $version (broker-$key, $(git -C "$repo" rev-parse --short HEAD)) in $out"
if [[ -n ${VP_RELEASE_SIGNING_KEY_FILE:-} ]]; then
  ssh-keygen -q -Y sign -f "$VP_RELEASE_SIGNING_KEY_FILE" -n vp-release "$tmp/manifest"
  cat "$tmp/manifest" "$tmp/manifest.sig" >"$out/manifest"
  echo "$staged"
else
  cp "$tmp/manifest" "$out/manifest.unsigned"
  echo "$staged, unsigned: release/sign-release.sh v$version signs and publishes it"
fi
