#!/usr/bin/env bash
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"

tag=${1:?usage: release/sign-release.sh vX.Y.Z [nano|yk1|yk2]}
yubikey=${2:-nano}
handle=$HOME/.ssh/release-$yubikey
[[ -f $handle ]] || { echo "no YubiKey key file at $handle" >&2; exit 1; }
slug=${VP_RELEASE_REPO:-GregTheGreek/VP}
die() { echo "$*; not signing" >&2; exit 1; }
sha() { if command -v sha256sum >/dev/null; then sha256sum; else shasum -a 256; fi | cut -c1-64; }
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

commit=$(git rev-parse "$tag^{commit}")
gh release download "$tag" -R "$slug" -D "$tmp" -p manifest.unsigned
manifest=$tmp/manifest.unsigned
field() { awk -v k="$1" '$1 == k { print $2; exit }' "$manifest"; }
[[ $(sed -n 1p "$manifest") == "vp-release-manifest 1" ]] || die "the draft's manifest is not a vp release manifest"
[[ $(field version) == "${tag#v}" ]] || die "the draft's manifest is for version $(field version), not $tag"
[[ $(field commit) == "$commit" ]] || die "the draft's manifest is for commit $(field commit), but your $tag is $commit"
[[ $(field key) == "$(install/build-key.sh "$commit")" ]] || die "the draft's manifest names a build key that isn't the one of $tag's build inputs"

while read -r sum path; do
  case $path in
  THIRD_PARTY_NOTICES | install/broker-builds.sha256 | dist/vp-macos.pkg) ;;
  dist/vp-linux-* | dist/vp-darwin-* | dist/vp-broker-linux-* | dist/vp-broker-darwin-* | dist/iron-proxy-linux-* | dist/iron-proxy-darwin-*) ;;
  LICENSE | install/*)
    [[ $(git show "$commit:$path" 2>/dev/null | sha) == "$sum" ]] || die "$path in the draft differs from $tag" ;;
  *) die "the draft's manifest lists $path, which is not a release file" ;;
  esac
done < <(awk '$1 ~ /^[0-9a-f]+$/ && length($1) == 64 { print $1, $2 }' "$manifest")
echo "the draft of $tag is for commit ${commit:0:12}, and its installers and licence are the committed ones"
echo "the builds are the release workflow's; install/release.sh on Linux at that commit rebuilds them to compare"

keygen=/opt/homebrew/opt/openssh/bin/ssh-keygen
[[ -x $keygen ]] || keygen=ssh-keygen
cp "$manifest" "$tmp/text"
echo "to sign the manifest, enter what YubiKey $yubikey asks for (nano: its PIN; yk1, yk2: the key file's passphrase), then touch it"
"$keygen" -q -Y sign -f "$handle" -n vp-release "$tmp/text"
cat "$tmp/text" "$tmp/text.sig" >"$tmp/manifest"
git show "$commit:install/get.sh" | sed -n "/^release_keys='/,/'\$/p" | sed "s/^release_keys='//; s/'\$//; s/^/vp-release /" >"$tmp/signers"
"$keygen" -Y verify -f "$tmp/signers" -I vp-release -n vp-release -s "$tmp/text.sig" <"$tmp/text" >/dev/null ||
  die "the signature doesn't verify against release_keys in $tag's install/get.sh"
gh release upload "$tag" "$tmp/manifest" -R "$slug" --clobber
gh release delete-asset "$tag" manifest.unsigned -R "$slug" --yes
gh release edit "$tag" -R "$slug" --draft=false --latest >/dev/null
echo "signed $tag with YubiKey $yubikey and published it: https://github.com/$slug/releases/tag/$tag"
