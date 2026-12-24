#!/bin/sh
set -eu
repo=${VP_RELEASE_REPO:-GregTheGreek/VP}
site=${VP_RELEASE_SITE:-https://github.com/$repo/releases}
release_keys='sk-ssh-ed25519@openssh.com AAAAGnNrLXNzaC1lZDI1NTE5QG9wZW5zc2guY29tAAAAIKJqyOoezJuW9aZSGKmNKkn6GObtU5BqhRfccsK2I5vjAAAABHNzaDo=
sk-ssh-ed25519@openssh.com AAAAGnNrLXNzaC1lZDI1NTE5QG9wZW5zc2guY29tAAAAIC/iTJAJm6PefJfrfQAarH0dICwX7duma6KjZ9iqqfVkAAAABHNzaDo=
sk-ssh-ed25519@openssh.com AAAAGnNrLXNzaC1lZDI1NTE5QG9wZW5zc2guY29tAAAAIClwHRfZPfJfi6LfEnxKleF2Wb6ctaWQIw6cuPAhuKswAAAAC3NzaDpyZWxlYXNl'
case $repo in
GregTheGreek/VP) again="curl -fsSL https://vp.gregthegreek.com/install | sh -s --" ;;
*) again="curl -fsSL https://raw.githubusercontent.com/$repo/main/install/get.sh | sh -s --" ;;
esac

main() {
  bold= reset=
  if [ -t 1 ] && [ -z "${NO_COLOR:-}" ] && [ "${TERM:-dumb}" != dumb ]; then
    bold=$(printf '\033[1m') reset=$(printf '\033[0m')
  fi
  case $(uname -s) in
  Darwin)
    os=darwin installer=-macos.sh
    if [ "$(sysctl -n hw.optional.arm64 2>/dev/null)" = 1 ]; then arch=arm64; else arch=x86_64; fi ;;
  Linux)
    os=linux installer=.sh
    case $(uname -m) in
    x86_64) arch=x86_64 ;;
    aarch64 | arm64) arch=aarch64 ;;
    *) echo "the vp broker runs on Linux x86_64 or aarch64, not $(uname -m)" >&2; exit 1 ;;
    esac ;;
  *) echo "the vp broker installs on a Mac or on Linux, not $(uname -s)" >&2; exit 1 ;;
  esac
  for c in curl ssh-keygen; do command -v $c >/dev/null || { echo "this needs $c" >&2; exit 1; }; done
  case $site in http://127.0.0.1:* | http://localhost:*) proto='=http,https' ;; *) proto='=https' ;; esac
  sha() { if command -v sha256sum >/dev/null; then sha256sum "$1"; else shasum -a 256 "$1"; fi | cut -c1-64; }
  d=$(mktemp -d)
  trap 'rm -rf "$d"' EXIT
  chmod 700 "$d"
  mkdir -p "$d/install" "$d/dist"

  fetch() {
    curl -fsSL --retry 3 --proto "$proto" --proto-redir "$proto" -o "$2" "$site/$1" ||
      { echo "could not download $site/$1" >&2; exit 1; }
  }
  if [ -n "${VP_VERSION:-}" ]; then fetch "download/v${VP_VERSION#v}/manifest" "$d/latest"; else fetch latest/download/manifest "$d/latest"; fi
  sed '/^-----BEGIN SSH SIGNATURE-----$/,$d' "$d/latest" >"$d/manifest"
  sed -n '/^-----BEGIN SSH SIGNATURE-----$/,$p' "$d/latest" >"$d/sig"
  printf '%s\n' "$release_keys" | sed 's/^/vp-release /' >"$d/signers"
  ssh-keygen -Y verify -f "$d/signers" -I vp-release -n vp-release -s "$d/sig" <"$d/manifest" >/dev/null 2>&1 &&
    [ "$(sed -n 1p "$d/manifest")" = "vp-release-manifest 1" ] ||
    { echo "the release at $site is not signed with one of vp's release keys; not installing it" >&2; exit 1; }
  version=$(awk '$1 == "version" { print $2 }' "$d/manifest")
  key=$(awk '$1 == "key" { print $2 }' "$d/manifest")
  case $version in '' | *[!0-9A-Za-z.+-]*) echo "the signed release names no version" >&2; exit 1 ;; esac

  installer=install/broker$installer
  awk -v o="$os" -v a="$arch" '$1 ~ /^[0-9a-f]+$/ && length($1) == 64 &&
    ($2 ~ /^(LICENSE|THIRD_PARTY_NOTICES|install\/iron-proxy\.base\.yaml)$/ ||
     $2 == "install/broker.sh" || $2 == "install/broker-macos.sh" || $2 == "install/broker-builds.sha256" || $2 == "install/update.sh" ||
     $2 ~ /^dist\/vp-(linux|darwin)-[a-z0-9_]+$/ || $2 == "dist/vp-broker-" o "-" a || $2 == "dist/iron-proxy-" o "-" a) { print $1, $2 }' \
    "$d/manifest" >"$d/files"
  echo "${bold}==>${reset} Downloading vp $version (broker-$key) for $os $arch"
  while read -r sum path; do
    fetch "download/v$version/${path##*/}" "$d/$path"
    got=$(sha "$d/$path")
    [ "$got" = "$sum" ] || { echo "$path from $site has sha256 $got, but the signed release lists $sum; not installing it" >&2; exit 1; }
  done <"$d/files"
  for f in "$installer" install/update.sh LICENSE THIRD_PARTY_NOTICES; do
    [ -f "$d/$f" ] || { echo "the signed release has no $f" >&2; exit 1; }
  done
  chmod 755 "$d/$installer"
  export VP_AGAIN="${VP_AGAIN:-$again}" VP_UPDATE_PIN="$release_keys" VP_UPDATE_SITE="$site" VP_UPDATE_MANIFEST="$d/manifest"
  if ( : </dev/tty ) 2>/dev/null; then
    "$d/$installer" --dist "$d/dist" "$@" </dev/tty
  else
    "$d/$installer" --dist "$d/dist" "$@"
  fi
}

main "$@"
