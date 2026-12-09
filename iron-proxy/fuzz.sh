#!/usr/bin/env bash
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
secs=${1:-60}
target=${3:-swap}
case $target in
  swap) pkg=internal/transform/secrets file=secrets_fuzz_test.go name=FuzzSecretsSwap dflt=corpus ;;
  binding) pkg=internal/transform/secrets file=binding_fuzz_test.go name=FuzzBinding dflt=corpus-binding ;;
  placeholders) pkg=internal/transform/secrets file=placeholders_fuzz_test.go name=FuzzPlaceholders dflt=corpus-placeholders ;;
  rules) pkg=internal/proxy file=rules_fuzz_test.go name=FuzzRules dflt=corpus-rules ;;
  *) echo "unknown target $target: use swap, binding, placeholders or rules" >&2; exit 2 ;;
esac
corpus=$(realpath -m "${2:-$here/fuzz/$dflt}")
if [[ ${VP_FUZZ_PREBUILT:-} == 1 && $secs != build ]]; then
  binary="$here/../fuzz/target/iron-proxy-secrets"
  [[ $target != rules ]] || binary="$here/../fuzz/target/iron-proxy-rules"
  [[ -x $binary ]] || { echo "missing prebuilt $binary" >&2; exit 1; }
  src=$(mktemp -d)
  trap 'rm -rf "$src"' EXIT
  mkdir -p "$corpus" "$src/testdata/fuzz"
  ln -s "$corpus" "$src/testdata/fuzz/$name"
  cd "$src"
  "$binary" -test.run '^$' -test.fuzz "^$name\$" -test.fuzztime "${secs}s" -test.fuzzcachedir "${GOCACHE:-$HOME/.cache/go-build}/fuzz/github.com/ironsh/iron-proxy/$pkg"
  exit $?
fi
TAG=$(grep -m1 '^TAG=' "$here/build.sh" | cut -d= -f2)
GO_VERSION=$(grep -m1 '^GO_VERSION=' "$here/build.sh" | cut -d= -f2)
if [[ "$(go env GOVERSION 2>/dev/null)" != "go$GO_VERSION" ]]; then
  goroot="$HOME/.cache/vp/go$GO_VERSION"
  if [[ ! -x "$goroot/bin/go" ]]; then
    os=$(uname -s | tr '[:upper:]' '[:lower:]') arch=$(uname -m)
    case "$arch" in x86_64) arch=amd64 ;; aarch64 | arm64) arch=arm64 ;; esac
    mkdir -p "$goroot"
    curl -fsSL "https://go.dev/dl/go$GO_VERSION.$os-$arch.tar.gz" | tar -xz -C "$goroot" --strip-components=1
  fi
  export PATH="$goroot/bin:$PATH"
fi
export GOTOOLCHAIN=local
src=$(mktemp -d)
trap 'rm -rf "$src"' EXIT
git -c advice.detachedHead=false clone -q --depth 1 --branch "$TAG" https://github.com/paradigmxyz/iron-proxy "$src"
for p in "$here"/patches/*.patch; do git -C "$src" apply "$p"; done
if [[ $secs == build ]]; then
  cp "$here"/fuzz/{secrets,binding,placeholders}_fuzz_test.go "$src/internal/transform/secrets/"
  cp "$here/fuzz/rules_fuzz_test.go" "$src/internal/proxy/"
  mkdir -p "$here/../fuzz/target"
  (cd "$src" && go test ./internal/transform/secrets -c -fuzz '^FuzzSecretsSwap$' -o "$here/../fuzz/target/iron-proxy-secrets")
  (cd "$src" && go test ./internal/proxy -c -fuzz '^FuzzRules$' -o "$here/../fuzz/target/iron-proxy-rules")
  exit 0
fi
cp "$here/fuzz/$file" "$src/$pkg/"
mkdir -p "$corpus" "$src/$pkg/testdata/fuzz"
ln -s "$corpus" "$src/$pkg/testdata/fuzz/$name"
cd "$src" && go test ./$pkg -run '^$' -fuzz "^$name\$" -fuzztime "${secs}s"
