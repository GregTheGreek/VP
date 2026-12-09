#!/usr/bin/env bash
set -euo pipefail
awk -F'\t' '$1 ~ /^[DR]/ || $2 ~ /^docs\/site\// || $3 ~ /^docs\/site\// { reached = 1 } END { exit !reached }'
