#!/usr/bin/env bash
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"

usage() {
  cat <<'EOF'
usage: release/ship.sh [--key [--local | --remote]] [--tries N] [--no-push]

Rebase the commits ahead of origin/main, then push them to main.
--key     before a release: build the release key of HEAD's build inputs and commit it on top
--local   build the key here with install/release.sh --no-upload (needs Linux)
--remote  push HEAD to a gate/ branch; the release-key workflow builds the key on a GitHub-hosted runner
--no-push  leave main alone
Default with --key: --local on Linux, else --remote. A rejected push rebases and tries again, up to N times (default 3).
EOF
}

mode='' tries=3 push=1 key=''
while (($#)); do
  case $1 in
    --key) key=1 ;;
    --local) mode=local ;;
    --remote) mode=remote ;;
    --no-push) push='' ;;
    --tries) tries=${2:?--tries needs a number}; shift ;;
    -h | --help) usage; exit 0 ;;
    *) usage >&2; exit 2 ;;
  esac
  shift
done
die() { echo "ship: $*" >&2; exit 1; }
key_branch=''
delete_key_branch() { [[ -z $key_branch ]] || git push -q origin --delete "$key_branch" 2>/dev/null || true; key_branch=''; }
trap delete_key_branch EXIT
if [[ -z $mode ]]; then
  if [[ $(uname -s) == Linux ]]; then mode=local; else mode=remote; fi
fi
[[ -z $(git status --porcelain --untracked-files=no) ]] || die "commit your changes first: ship pushes commits, not the working tree"
git symbolic-ref -q HEAD >/dev/null || die "check out a branch first"

committed_key() { awk '$1 == "key" {print $2}' install/broker-builds.sha256; }
key_is_stale() { [[ $(install/build-key.sh) != "$(committed_key)" ]]; }
commit_release_key() {
  git add install/broker-builds.sha256 THIRD_PARTY_NOTICES
  git commit -q -m "Release key $(committed_key) for the build inputs at $(git rev-parse --short HEAD)"
}

key_local() {
  install/release.sh --no-upload >/dev/null
  commit_release_key
}

find_key_run() {
  local sha=$1 id=''
  for _ in $(seq 60); do
    id=$(gh run list --limit 50 --json databaseId,headSha,workflowName \
      --jq ".[] | select(.workflowName == \"release-key\" and .headSha == \"$sha\") | .databaseId" 2>/dev/null | head -1)
    [[ -n $id ]] && { echo "$id"; return; }
    sleep 5
  done
  return 1
}

key_remote() {
  command -v gh >/dev/null || die "--remote needs the GitHub CLI (gh), signed in"
  local sha id url got
  sha=$(git rev-parse HEAD)
  key_branch="gate/$(git symbolic-ref --short HEAD | tr -c 'A-Za-z0-9._-' '-' | cut -c1-40)-${sha:0:12}"
  git push -q -f origin "HEAD:refs/heads/$key_branch" 2>/dev/null
  id=$(find_key_run "$sha") || die "no release-key run started for $key_branch within five minutes"
  url=$(gh run view "$id" --json url --jq .url)
  echo "ship: building the release key for $sha in CI: $url"
  if ! gh run watch "$id" --exit-status --interval 20 >/dev/null; then
    gh run view "$id" --log-failed 2>/dev/null | tail -40 >&2 || true
    die "the release-key build failed: $url"
  fi
  got=$(mktemp -d)
  gh run download "$id" -n release-key -D "$got" >/dev/null || { rm -rf "$got"; die "the run uploaded no release key: $url"; }
  cp "$got/broker-builds.sha256" install/broker-builds.sha256
  cp "$got/THIRD_PARTY_NOTICES" THIRD_PARTY_NOTICES
  rm -rf "$got"
  key_is_stale && die "the runner's release key does not match the build inputs here"
  commit_release_key
  delete_key_branch
}

for attempt in $(seq "$tries"); do
  git fetch -q origin main
  git rebase -q origin/main || { git rebase --abort; die "the rebase onto origin/main conflicts: resolve it, then ship again"; }
  if [[ $key ]]; then
    if key_is_stale; then
      echo "ship: attempt $attempt of $tries, building the release key $mode"
      "key_$mode"
      echo "ship: committed release key $(committed_key)"
    else
      echo "ship: release key $(committed_key) already matches the build inputs"
    fi
  fi
  (($(git rev-list --count origin/main..HEAD) > 0)) || { echo "ship: nothing ahead of origin/main"; exit 0; }
  [[ $push ]] || { echo "ship: ready at $(git rev-parse --short HEAD); --no-push, so main is untouched"; exit 0; }
  if git push -q origin HEAD:main; then
    echo "ship: pushed $(git rev-parse --short HEAD) to main"
    [[ ! $key ]] || echo "ship: main carries the release key of its build inputs; the maintainer can tag it (release/README.md, The release tag)"
    exit 0
  fi
  echo "ship: main moved; rebasing again"
done
die "main kept moving: gave up after $tries attempts"
