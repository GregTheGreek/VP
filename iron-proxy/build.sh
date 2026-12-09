#!/usr/bin/env bash
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
out="$(realpath -m "${1:?usage: build.sh <output-binary>}")"

TAG=v0.57.0
BUILD=static
GO_VERSION=1.27.3

if [[ "$(go env GOVERSION 2>/dev/null)" != "go$GO_VERSION" ]]; then
  goroot="$HOME/.cache/vp/go$GO_VERSION"
  if [[ ! -x "$goroot/bin/go" ]]; then
    os=$(uname -s | tr '[:upper:]' '[:lower:]')
    arch=$(uname -m)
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
for p in "$here"/patches/*.patch; do
  git -C "$src" apply "$p"
done
(cd "$src" && CGO_ENABLED=0 go build -trimpath -o "$out" ./cmd/iron-proxy)
echo "$TAG+$BUILD+$(cat "$here"/patches/*.patch | sha256sum | cut -c1-12)"
