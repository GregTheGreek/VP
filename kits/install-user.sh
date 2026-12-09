#!/bin/sh
set -eu
broker=${VP_BROKER:?set VP_BROKER to the broker, such as https://203.0.113.7:9094}
cred=${VP_ENROLL:?set VP_ENROLL to the one-time code vpe_... or the machine token vpm_...}
home=${VP_HOME:-${XDG_DATA_HOME:-$HOME/.local/share}/vp}
tok=${VP_TOKEN_FILE:-$home/token}

case "$(uname -s)-$(uname -m)" in
Linux-x86_64 | Linux-amd64) build=linux-x86_64 ;;
Linux-aarch64 | Linux-arm64) build=linux-aarch64 ;;
Darwin-arm64) build=darwin-arm64 ;;
Darwin-x86_64) build=darwin-x86_64 ;;
*) echo "There is no vp build for $(uname -sm)." >&2; exit 1 ;;
esac
sha256() { if command -v sha256sum >/dev/null; then sha256sum "$1"; else shasum -a 256 "$1"; fi | cut -d' ' -f1; }
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

fetch() {
  set -- "$1" "$2" -sS -o "$2" -w '%{http_code}' -H "Authorization: Bearer $cred"
  if [ -n "${VP_PIN:-}" ]; then
    set -- "$@" --pinnedpubkey "sha256//${VP_PIN#sha256//}" -k
  elif [ -n "${VP_CACERT:-}" ]; then
    set -- "$@" --cacert "$VP_CACERT"
  fi
  path=$1 out=$2
  shift 2
  code=$(curl "$@" "$broker/v1/$path") || exit 1
  [ "$code" = 200 ] || { echo "$broker/v1/$path: HTTP $code: $(cat "$out")" >&2; exit 1; }
}
quoted() { awk -v k="$1" -v q="'" 'index($0, k "=" q) == 1 { on = 1; $0 = substr($0, length(k) + 3) } on { if (substr($0, length($0)) == q) { print substr($0, 1, length($0) - 1); exit } print }' "$2"; }

fetch install "$tmp/install.sh"
sums=$(quoted sums "$tmp/install.sh")
proxy=$(sed -n 's/^proxy=\${VP_PROXY:-\(.*\)}$/\1/p' "$tmp/install.sh")
want=$(printf '%s\n' "$sums" | awk -v f="vp-$build" '$2 == f { print $1 }')
[ -n "$want" ] && [ -n "$proxy" ] || { echo "$broker sent an installer this script can't read (no vp-$build checksum or proxy)" >&2; exit 1; }
fetch "vp?build=$build" "$tmp/vp"
got=$(sha256 "$tmp/vp")
[ "$got" = "$want" ] || { echo "vp-$build from $broker has sha256 $got, expected $want; not installing it" >&2; exit 1; }

umask 077
mkdir -p "$home/bin"
quoted ca "$tmp/install.sh" >"$home/ca.crt"
awk '/^cat >"\$tmp\/AGENTS.md" <</ { on = 1; next } on && /^EOF$/ { exit } on' "$tmp/install.sh" >"$home/AGENTS.md"
install -m 755 "$tmp/vp" "$home/vp"
cat >"$home/bin/vp" <<EOF
#!/bin/sh
export VP_BROKER="\${VP_BROKER:-$broker}" VP_PROXY="\${VP_PROXY:-$proxy}" VP_CA="\${VP_CA:-$home/ca.crt}" VP_TOKEN_FILE="\${VP_TOKEN_FILE:-$tok}" VP_AGENTS_MD="\${VP_AGENTS_MD:-$home/AGENTS.md}"
exec "$home/vp" "\$@"
EOF
chmod 755 "$home" "$home/bin" "$home/bin/vp"
chmod 644 "$home/ca.crt" "$home/AGENTS.md"

case $cred in
vpe_* | vpk_*)
  after=
  [ -z "${VP_ENROLL_AFTER:-}" ] || ! "$home/bin/vp" enroll 2>&1 | grep -q -- --after || after=$VP_ENROLL_AFTER
  VP_TOKEN_FILE=$tok "$home/bin/vp" enroll "$cred" ${after:+--after "$after"} >/dev/null ;;
vpm_*) [ "$(cat "$tok" 2>/dev/null)" = "$cred" ] || { mkdir -p "$(dirname "$tok")" && printf '%s\n' "$cred" >"$tok"; } ;;
*) echo "VP_ENROLL is neither a one-time code (vpe_...), a machine key (vpk_...) nor a machine token (vpm_...)" >&2; exit 1 ;;
esac
chmod 600 "$tok"
machine=$(VP_TOKEN_FILE=$tok VP_JSON=1 "$home/bin/vp" list --json | sed -n 's/.*"machine": *"\([^"]*\)".*/\1/p' | head -1)
echo "vp is installed in $home/bin/vp: machine ${machine:-?} on $broker, proxy $proxy, token in $tok, vp-$build sha256 $got."
