#!/usr/bin/env bash
set -euo pipefail

site=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
repo=$(git -C "$site" rev-parse --show-toplevel)
origin=${DOCS_ORIGIN:-https://docs.vp.gregthegreek.com}
next_ref=$(git -C "$repo" rev-parse --verify "${DOCS_NEXT_REF:-HEAD}^{commit}")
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
latest=${tags[0]:-}

versions=$(
  {
    [[ -n $latest ]] && jq -n --arg text "$latest (latest)" --arg link "$origin/" '{$text, $link}'
    for tag in "${tags[@]:1}"; do jq -n --arg text "$tag" --arg link "$origin/$tag/" '{$text, $link}'; done
    jq -n --arg text 'next (main)' --arg link "$origin/next/" '{$text, $link}'
  } | jq -sc .
)

latest_link="[Read the docs for the latest release]($origin/)"
next_banner="Unreleased: these docs follow \`main\` and may describe features no release has yet. $latest_link"
old_banner="You are reading the docs for an older release. $latest_link"
[[ -n $latest ]] || next_banner='Unreleased: these docs follow `main`, and vp has no release with versioned docs yet.'

build() {
  local ref=$1 base=$2 label=$3 banner=$4
  local tree="$work/$(git -C "$repo" rev-parse --short=12 "$ref^{commit}")"
  if [[ ! -d $tree ]]; then
    git -C "$repo" worktree add --detach --quiet "$tree" "$ref"
    (cd "$tree/docs/site" && npm ci --ignore-scripts --no-fund --no-audit --loglevel=error)
  fi
  (cd "$tree/docs/site" && DOCS_BASE=$base DOCS_VERSION=$label DOCS_VERSIONS=$versions DOCS_BANNER=$banner npm run build)
  mkdir -p "$out$base"
  cp -R "$tree/docs/site/dist/public/." "$out$base/"
}

rm -rf "$out"
if [[ -n $latest ]]; then
  build "$latest" '' "$latest (latest)" ''
else
  build "$next_ref" '' 'next (main)' "$next_banner"
fi
build "$next_ref" /next 'next (main)' "$next_banner"
for tag in "${tags[@]}"; do
  if [[ $tag == "$latest" ]]; then
    build "$tag" "/$tag" "$tag (latest)" ''
  else
    build "$tag" "/$tag" "$tag" "$old_banner"
  fi
done
echo "docs: built root ($([[ -n $latest ]] && echo "$latest" || echo next)), next and ${#tags[@]} release version(s) into dist/site"
