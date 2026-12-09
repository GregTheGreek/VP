#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
rev=${1:-HEAD}
eval "$(grep -m1 '^inputs=(' install/release.sh)"
git ls-tree -r "$rev" -- "${inputs[@]}" |
  awk -F'\t' '$2 !~ /\.md$/ { split($1, m, " "); print $2, m[1], m[3] }' |
  LC_ALL=C sort |
  if command -v sha256sum >/dev/null; then sha256sum; else shasum -a 256; fi |
  cut -c1-12
