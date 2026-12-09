#!/usr/bin/env bash
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"

tag=${1:?usage: release/tag-release.sh vX.Y.Z}
version=$(sed -n 's/^version = "\(.*\)"$/\1/p' Cargo.toml | head -1)
[[ $tag == "v$version" ]] || { echo "Cargo.toml is version $version, so this release is v$version, not $tag: the release workflow builds a release only under the tag that names its version" >&2; exit 1; }
[[ -z $(git status --porcelain --untracked-files=no) ]] || { echo "commit or stash your changes first: the tag names HEAD" >&2; exit 1; }
git fetch -q origin main
[[ $(git rev-parse HEAD) == "$(git rev-parse origin/main)" ]] || { echo "HEAD is not origin/main: release what main holds" >&2; exit 1; }
git -c tag.gpgsign=false tag -a "$tag" -m "vp ${tag#v}"
git push origin "$tag"
echo "pushed $tag; the release workflow builds it. When its draft is staged, sign and publish it with: release/sign-release.sh $tag"
