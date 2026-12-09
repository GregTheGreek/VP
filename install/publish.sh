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
want=$(git -C "$repo" show HEAD:install/broker-builds.sha256 | awk '$1 == "key" { print $2 }')
[[ $key == "$want" ]] || { echo "HEAD's build inputs hash to $key, but its install/broker-builds.sha256 says $want: run release/ship.sh --key first" >&2; exit 1; }
mkdir -p "$tmp/install" "$tmp/dist"
for f in LICENSE THIRD_PARTY_NOTICES install/broker.sh install/broker-macos.sh install/update.sh install/broker-builds.sha256 install/iron-proxy.base.yaml; do git -C "$repo" show "HEAD:$f" >"$tmp/$f"; done
matches() {
  local s f
  while read -r s f; do [[ -f $1/$f && $(sha "$1/$f") == "$s" ]] || return 1; done < <(awk '$1 != "key"' "$tmp/install/broker-builds.sha256")
}
dist=${2:-$repo/target/broker-builds}
if ! matches "$dist"; then
  echo "downloading the GitHub release broker-$key"
  gh release download "broker-$key" -R "$slug" -D "$tmp/gh" -p 'vp-*' -p 'iron-proxy-*' >/dev/null
  dist=$tmp/gh
fi
for f in $(awk '$1 != "key" { print $2 }' "$tmp/install/broker-builds.sha256"); do
  [[ $(sha "$dist/$f") == $(awk -v f="$f" '$2 == f { print $1 }' "$tmp/install/broker-builds.sha256") ]] ||
    { echo "$dist/$f doesn't match install/broker-builds.sha256; not publishing" >&2; exit 1; }
  cp "$dist/$f" "$tmp/dist/$f"
done

if [[ -n ${VP_RELEASE_SIGNING_KEY_FILE:-} ]]; then
  cp "$VP_RELEASE_SIGNING_KEY_FILE" "$tmp/signing-key"
elif [[ -n ${VP_RELEASE_SIGNING_KEY_B64:-} ]]; then
  printf %s "$VP_RELEASE_SIGNING_KEY_B64" | base64 -d >"$tmp/signing-key"
else
  echo "no release signing key: set VP_RELEASE_SIGNING_KEY_FILE or VP_RELEASE_SIGNING_KEY_B64 (release/README.md)" >&2
  exit 1
fi
chmod 600 "$tmp/signing-key"
pin=$(ssh-keygen -y -f "$tmp/signing-key" | cut -d' ' -f1-2)
pinned=$(sed -n "s/^release_key='\(.*\)'$/\1/p" "$repo/install/get.sh")
[[ $pin == "$pinned" || -n ${VP_RELEASE_ANY_KEY:-} ]] || { echo "the signing key isn't release_key in install/get.sh" >&2; exit 1; }
published=$(date -u +%s)
version=$(git -C "$repo" show HEAD:Cargo.toml | sed -n 's/^version = "\(.*\)"$/\1/p' | head -1)
"$repo/install/macos-release.sh" "$tmp" "$key" "$published" "$version" "$site" "$pin"
{
  echo "vp-release-manifest 1"
  echo "key $key"
  echo "commit $(git -C "$repo" rev-parse HEAD)"
  echo "published $published"
  echo "version $version"
  (cd "$tmp" && for f in LICENSE THIRD_PARTY_NOTICES install/* dist/*; do echo "$(sha "$f")  $f"; done)
} >"$tmp/manifest"
ssh-keygen -q -Y sign -f "$tmp/signing-key" -n vp-release "$tmp/manifest"
rm -f "$tmp/signing-key"
cp "$tmp/LICENSE" "$tmp/THIRD_PARTY_NOTICES" "$tmp"/install/* "$tmp"/dist/* "$out/"
cat "$tmp/manifest" "$tmp/manifest.sig" >"$out/manifest"
echo "staged vp $version (broker-$key, $(git -C "$repo" rev-parse --short HEAD)) in $out"
