#!/usr/bin/env bash
set -euo pipefail
repo=$(cd "$(dirname "$0")/.." && pwd)
upload=1
[[ ${1:-} != --no-upload ]] || upload=
inputs=(Cargo.toml Cargo.lock src crates iron-proxy install/build-dist.sh install/release.sh install/machine.sh)
[[ -z $(git -C "$repo" status --porcelain -- "${inputs[@]}") ]] ||
  { echo "commit your changes to ${inputs[*]} first: the release is keyed by HEAD" >&2; exit 1; }
key=$("$repo/install/build-key.sh")
out=$repo/target/broker-builds
rm -rf "$out" && mkdir -p "$out"

"$repo/install/build-dist.sh" "$out" >/dev/null
for target in darwin-arm64 darwin-x86_64 linux-x86_64 linux-aarch64; do
  echo "building iron-proxy-$target"
  goarch=${target#*-}
  goarch=${goarch/x86_64/amd64}
  GOOS=${target%-*} GOARCH=${goarch/aarch64/arm64} "$repo/iron-proxy/build.sh" "$out/iron-proxy-$target" >/dev/null
done
rm "$out/SHA256SUMS"
{
  echo "key $key"
  (cd "$out" && sha256sum vp-* iron-proxy-*)
} >"$repo/install/broker-builds.sha256"
cat "$repo/install/broker-builds.sha256"
[[ -f $HOME/.cargo/env ]] && source "$HOME/.cargo/env"
python3 "$repo/install/notices.py" "$out/iron-proxy-darwin-arm64" >"$out/THIRD_PARTY_NOTICES" ||
  { echo "install/notices.py failed; THIRD_PARTY_NOTICES left as it was" >&2; exit 1; }
[[ -s $out/THIRD_PARTY_NOTICES ]] || { echo "install/notices.py wrote nothing; THIRD_PARTY_NOTICES left as it was" >&2; exit 1; }
cp "$out/THIRD_PARTY_NOTICES" "$repo/THIRD_PARTY_NOTICES"

[[ -n $upload ]] || exit 0
slug=$(git -C "$repo" remote get-url origin 2>/dev/null | sed -nE 's#^(https://|git@|ssh://git@)github\.com[:/]([^ ]*)$#\2#p' | sed 's#\.git$##')
slug=${VP_RELEASE_REPO:-${slug:-GregTheGreek/VP}}
if gh release view "broker-$key" -R "$slug" >/dev/null 2>&1; then
  echo "release broker-$key exists; replacing its files"
  gh release upload "broker-$key" -R "$slug" --clobber "$out"/vp-* "$out"/iron-proxy-* "$repo/LICENSE" "$repo/THIRD_PARTY_NOTICES"
else
  gh release create "broker-$key" -R "$slug" --target "$(git -C "$repo" rev-parse HEAD)" --prerelease \
    --title "Broker builds $key" \
    --notes "Built by install/release.sh at $(git -C "$repo" rev-parse --short HEAD). install/broker.sh and install/broker-macos.sh install them when their checksums match install/broker-builds.sha256; rebuild them on Linux with \`install/release.sh --no-upload\` to compare." \
    "$out"/vp-* "$out"/iron-proxy-* "$repo/LICENSE" "$repo/THIRD_PARTY_NOTICES"
fi
echo "Commit install/broker-builds.sha256 and THIRD_PARTY_NOTICES with this change."
