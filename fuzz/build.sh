#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
toolchain=$(awk -F'"' '/^channel =/ {print $2}' rust-toolchain.toml)
host=$(rustc +"$toolchain" -vV | awk '/^host:/ {print $2}')
cargo +"$toolchain" fuzz build vp --target "$host" --target-dir target
install -m 755 "target/$host/release/vp" target/fuzz-vp
