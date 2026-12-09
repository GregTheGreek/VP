#!/usr/bin/env bash
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"

tag=${1:?usage: release/tag-release.sh vX.Y.Z [1|2]}
yubikey=${2:-1}
handle=$HOME/.ssh/vp-release-tag-$yubikey
[[ -f $handle ]] || { echo "no YubiKey key file at $handle" >&2; exit 1; }
want=$(install/build-key.sh)
have=$(awk '$1 == "key" {print $2}' install/broker-builds.sha256)
[[ $want == "$have" ]] || { echo "HEAD carries release key $have, but its build inputs hash to $want: run release/ship.sh --key first, then tag the commit it pushes" >&2; exit 1; }
version=$(sed -n 's/^version = "\(.*\)"$/\1/p' Cargo.toml | head -1)
[[ $tag == "v$version" ]] || { echo "Cargo.toml is version $version, so this release is v$version, not $tag: the release workflow publishes a release only under the tag that names its version" >&2; exit 1; }
public_email=16929357+GregTheGreek@users.noreply.github.com
keygen=/opt/homebrew/opt/openssh/bin/ssh-keygen
[[ -x $keygen ]] || keygen=ssh-keygen
git -c gpg.format=ssh -c gpg.ssh.program="$keygen" -c user.signingkey="$handle" -c user.email="$public_email" tag -s "$tag" -m "vp ${tag#v}"
echo "signed $tag with YubiKey $yubikey; release it with: git push origin $tag"
