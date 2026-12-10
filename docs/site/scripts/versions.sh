#!/usr/bin/env bash
set -euo pipefail

site=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
repo=$(git -C "$site" rev-parse --show-toplevel)
origin=${DOCS_ORIGIN:-https://docs.vp.gregthegreek.com}
latest_ref=$(git -C "$repo" rev-parse --verify "${DOCS_LATEST_REF:-HEAD}^{commit}")
out="$site/dist/site"
work=$(mktemp -d)

cleanup() {
  for tree in "$work"/*/; do
    [[ -d $tree ]] && git -C "$repo" worktree remove --force "$tree"
  done
  rm -rf "$work"
}
trap cleanup EXIT

tags=()
while read -r tag; do
  if [[ $tag =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] && git -C "$repo" cat-file -e "$tag:docs/site/scripts/versions.sh" 2>/dev/null; then
    tags+=("$tag")
  fi
done < <(git -C "$repo" tag --list 'v*' --sort=-v:refname)

versions=$(
  {
    jq -n --arg text 'latest (main)' --arg link "$origin/" '{$text, $link}'
    for tag in "${tags[@]}"; do jq -n --arg text "$tag" --arg link "$origin/$tag/" '{$text, $link}'; done
  } | jq -sc .
)

build() {
  local ref=$1 base=$2 label=$3 banner=$4
  local tree
  tree="$work/$(git -C "$repo" rev-parse --short=12 "$ref^{commit}")"
  if [[ ! -d $tree ]]; then
    git -C "$repo" worktree add --detach --quiet "$tree" "$ref"
    (cd "$tree/docs/site" && npm ci --ignore-scripts --no-fund --no-audit --loglevel=error)
  fi
  (cd "$tree/docs/site" && DOCS_BASE=$base DOCS_VERSION=$label DOCS_VERSIONS=$versions DOCS_BANNER=$banner npm run build)
  mkdir -p "$out$base"
  cp -R "$tree/docs/site/dist/public/." "$out$base/"
}

rm -rf "$out"
build "$latest_ref" '' 'latest (main)' ''
for tag in "${tags[@]}"; do
  build "$tag" "/$tag" "$tag" "These are the docs as released in $tag. [Read the latest docs]($origin/)"
done
echo "docs: built latest (main) at the root and ${#tags[@]} release version(s) into dist/site"
