#!/usr/bin/env bash
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"

tag=${1:?usage: release/sign-release.sh vX.Y.Z [1|2]}
yubikey=${2:-1}
handle=$HOME/.ssh/vp-release-tag-$yubikey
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
builds=$(git show "$commit:install/broker-builds.sha256")
[[ $(sed -n 1p "$manifest") == "vp-release-manifest 1" ]] || die "the draft's manifest is not a vp release manifest"
[[ $(field version) == "${tag#v}" ]] || die "the draft's manifest is for version $(field version), not $tag"
[[ $(field commit) == "$commit" ]] || die "the draft's manifest is for commit $(field commit), but $tag is $commit"
[[ $(field key) == "$(awk '$1 == "key" { print $2 }' <<<"$builds")" ]] || die "the draft's manifest names a release key that $tag doesn't carry"

apple_signed=()
while read -r sum path; do
  case $path in
  install/broker-builds.sha256 | dist/vp-macos.pkg) ;;
  LICENSE | THIRD_PARTY_NOTICES | install/*)
    [[ $(git show "$commit:$path" 2>/dev/null | sha) == "$sum" ]] || die "$path in the draft differs from $tag" ;;
  dist/*)
    want=$(awk -v f="${path#dist/}" '$2 == f { print $1 }' <<<"$builds")
    [[ -n $want ]] || die "$path in the draft is not a build of $tag"
    if [[ $want != "$sum" ]]; then
      [[ $path == dist/*-darwin-* ]] || die "$path in the draft differs from the reproducible build of $tag"
      apple_signed+=("${path#dist/}")
    fi ;;
  *) die "the draft's manifest lists $path, which is not a release file" ;;
  esac
done < <(awk '$1 ~ /^[0-9a-f]+$/ && length($1) == 64 { print $1, $2 }' "$manifest")
echo "the draft of $tag matches commit ${commit:0:12}: its scripts, licences and Linux builds are the committed ones"
[[ ${#apple_signed[@]} == 0 ]] || echo "Apple-signed, so different from the reproducible builds (install/macho-unsigned.py compares them): ${apple_signed[*]}"

keygen=/opt/homebrew/opt/openssh/bin/ssh-keygen
[[ -x $keygen ]] || keygen=ssh-keygen
cp "$manifest" "$tmp/text"
echo "touch YubiKey $yubikey to sign the manifest"
"$keygen" -q -Y sign -f "$handle" -n vp-release "$tmp/text"
cat "$tmp/text" "$tmp/text.sig" >"$tmp/manifest"
git show "$commit:install/get.sh" | sed -n "/^release_keys='/,/'\$/p" | sed "s/^release_keys='//; s/'\$//; s/^/vp-release /" >"$tmp/signers"
"$keygen" -Y verify -f "$tmp/signers" -I vp-release -n vp-release -s "$tmp/text.sig" <"$tmp/text" >/dev/null ||
  die "the signature doesn't verify against release_keys in $tag's install/get.sh"
gh release upload "$tag" "$tmp/manifest" -R "$slug" --clobber
gh release delete-asset "$tag" manifest.unsigned -R "$slug" --yes
gh release edit "$tag" -R "$slug" --draft=false --latest >/dev/null
echo "signed $tag with YubiKey $yubikey and published it: https://github.com/$slug/releases/tag/$tag"
