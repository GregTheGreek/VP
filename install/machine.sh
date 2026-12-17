#!/bin/sh
set -eu
broker=${VP_BROKER:-@BROKER@}
proxy=${VP_PROXY:-@PROXY@}
ca='@CA@'
sums='@SHA256SUMS@'
cred=${VP_ENROLL:-@CREDENTIAL@}
pin='@PIN@'
pair='@PAIR@'
if [ -e /etc/vp/broker.env ]; then
  echo "This computer is the vp broker (it has /etc/vp/broker.env). Run this line on the computer your agents run on, not here: it would replace the broker's own vp command. To use vp on the broker itself (--network local), run: vp enroll <the vpe_ code>" >&2
  exit 1
fi
if [ -n "$pair" ] && [ -z "$cred" ]; then
  ( : </dev/tty ) 2>/dev/null || { echo "This line asks for the pairing code the broker printed: run it in your own terminal, not through an agent." >&2; exit 1; }
  printf 'Pairing code from the broker (input hidden): ' >/dev/tty
  stty -echo </dev/tty; IFS= read -r cred </dev/tty || true; stty echo </dev/tty; echo >/dev/tty
  [ -n "$cred" ] || { echo "no pairing code entered: run the line again and type the code the broker printed" >&2; exit 1; }
fi

case "$(uname -s)-$(uname -m)" in
Linux-x86_64 | Linux-amd64) build=linux-x86_64 ;;
Linux-aarch64 | Linux-arm64) build=linux-aarch64 ;;
Darwin-arm64) build=darwin-arm64 ;;
Darwin-x86_64) build=darwin-x86_64 ;;
*)
  echo "There is no vp build for $(uname -sm). Build vp from the repository (cargo build --release)" >&2
  echo "and set VP_BROKER=$broker VP_PROXY=$proxy VP_CA=<the broker's ca.crt>." >&2
  exit 1
  ;;
esac
want=$(printf '%s\n' "$sums" | awk -v f="vp-$build" '$2 == f { print $1 }')
[ -n "$want" ] || { echo "The broker at $broker has no vp build for $build." >&2; exit 1; }
sha256() { if command -v sha256sum >/dev/null; then sha256sum "$1"; else shasum -a 256 "$1"; fi | cut -d' ' -f1; }
sudo=
[ "$(id -u)" = 0 ] || sudo=sudo
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cacert=$tmp/ca.crt

get() {
  code=$(curl -sS --cacert "$cacert" -o "$tmp/$1" -w '%{http_code}' ${cred:+-H "Authorization: Bearer $cred"} "$broker/v1/$2") || exit 1
  [ "$code" = 200 ] || { echo "$broker/v1/$2: HTTP $code: $(cat "$tmp/$1")" >&2; exit 1; }
}
printf '%s\n' "$ca" >"$cacert"
get vp "vp?build=$build"
got=$(sha256 "$tmp/vp")
[ "$got" = "$want" ] || { echo "vp-$build from $broker has sha256 $got, expected $want; not installing it" >&2; exit 1; }

um=$(umask)
umask 022
$sudo install -d -m 755 /usr/local/lib /usr/local/lib/vp /usr/local/bin /etc/vp
$sudo install -m 755 "$tmp/vp" /usr/local/lib/vp/vp
$sudo install -m 644 "$tmp/ca.crt" /etc/vp/ca.crt
cacert=/etc/vp/ca.crt
cat >"$tmp/wrapper" <<EOF
#!/bin/sh
export VP_BROKER="\${VP_BROKER:-$broker}" VP_PROXY="\${VP_PROXY:-$proxy}" VP_CA="\${VP_CA:-/etc/vp/ca.crt}"
exec /usr/local/lib/vp/vp "\$@"
EOF
$sudo install -m 755 "$tmp/wrapper" /usr/local/bin/vp
cat >"$tmp/AGENTS.md" <<'EOF'
## Credentials (vp)

Credentials on this machine are placeholders (such as `ph_…`); `vp list --json` shows each one's variable. A proxy swaps in the real value only on requests the owner's grant allows. Never ask for a real key, and don't route around the proxy.

- `vp list --json`: what this machine is granted (`granted`: variable, secret, provider, host, the methods and paths in `allowed`, expiry, `status`) and the other secrets on the broker you could ask the owner for (`available`, names only). Run `vp list` itself directly; it needs no `vp run`.
- Run programs that need a credential with `vp run -- <command>`. When `VP_UP` is set, the machine runs `vp up`: commands already have the placeholders and the proxy, so run them as they are, without `vp run`, which would put the machine token into their environment.
- Every refusal is one JSON object: `error` (a code below) and `message` (what happened and what to ask the owner for), with `var`, `secret`, `machine`, `id` (grant) and `grant_link` when known. The proxy answers HTTP 403 with it as the body (header `X-Iron-Denied`); `vp` prints it on stderr with `--json` or `VP_JSON=1`.

| error | meaning | do |
| --- | --- | --- |
| `not_granted` | this machine has no grant for the variable | the owner was asked (see below); wait and retry |
| `credential_outside_rules` | the request is outside the grant's methods or paths | stay inside `allowed`; if the task needs it, the owner was asked (see below); wait and retry |
| `credential_revoked`, `credential_expired` | the grant ended | ask the owner for a new grant |
| `credential_rate_limited` | the grant admitted its limit in the last 60 seconds | wait 60 seconds, then retry; do not route around the proxy |
| `credential_max_requests` | the grant used its total request allowance | ask the owner for a new grant |
| `credential_budget_unavailable` | the proxy could not find the grant's budget state | tell the owner to run `vp apply`; do not bypass the proxy |
| `credential_wrong_machine` | the placeholder or token belongs to another machine | use it only on its machine |
| `credential_no_client_credential` | sent without `vp run`'s proxy settings | run the command under `vp run --` |
| `no_token`, `bad_token`, `token_revoked`, `not_registered` | the broker doesn't recognize this machine | ask the owner to enroll it (`vp machine token NAME`) |
| `relay_refused` | `vp up`'s relay serves only the user that started it, and only proxy requests and the catalog | run the command as that user, through the proxy |
| `broker_unreachable`, `proxy_unreachable` | the broker is down or off the network | check the network, then tell the owner |

When the owner has an owner page, `not_granted` and `credential_outside_rules` ask the owner for you: the broker records the machine, secret, host, method and path (never a value) and notifies them, and the message says so. Then:

- Keep working on what doesn't need the credential. Retry the same command after 60 seconds, then every few minutes, under `vp run` again (under `vp up`, in a new shell): an approved grant needs no restart of anything else.
- `vp list --json` shows your asks under `asks`, each with `status` `pending`, `approved` (retry now), `declined` (stop asking and tell the user the task needs it) or `expired` (a new refusal asks again).
- An approval is short (an hour by default) and only covers what was asked. Don't retry in a tight loop: a machine gets at most 5 open asks, and more are not sent.
- Never look for another way to the key: no other machine's placeholder, no reading the broker's files, no going around the proxy.

A provider 401 or 403 without this JSON means the request never carried a granted placeholder: check `vp list --json`.
EOF
$sudo install -m 644 "$tmp/AGENTS.md" /etc/vp/AGENTS.md
umask "$um"
for f in "$HOME/.claude/CLAUDE.md" "$HOME/.codex/AGENTS.md" "${XDG_CONFIG_HOME:-$HOME/.config}/amp/AGENTS.md"; do
  [ ! -L "$f" ] || [ -e "$f" ] || rm -f "$f"
  [ ! -L "$f" ] || f=$(cd "$(dirname "$f")" && cd "$(dirname "$(readlink "$f")")" && pwd)/$(basename "$(readlink "$f")")
  mkdir -p "$(dirname "$f")"
  { [ -f "$f" ] && awk '/^<!-- vp:begin -->$/ { skip = 1 } !skip { print } /^<!-- vp:end -->$/ { skip = 0 }' "$f"
    echo '<!-- vp:begin -->'; cat "$tmp/AGENTS.md"; echo '<!-- vp:end -->'; } >"$tmp/agent-md" && cat "$tmp/agent-md" >"$f"
done

tok=${VP_TOKEN_FILE:-${XDG_CONFIG_HOME:-$HOME/.config}/vp/token}
case $cred in
vpe_* | vpk_*) /usr/local/bin/vp enroll "$cred" || exit 1 ;;
vpm_*) [ "$(cat "$tok" 2>/dev/null)" = "$cred" ] || (umask 077 && mkdir -p "$(dirname "$tok")" && echo "$cred" >"$tok") ;;
esac

auth=
[ -f "$tok" ] && auth="Authorization: Bearer $(cat "$tok")"
machine=$(curl -sS --cacert "$cacert" ${auth:+-H "$auth"} "$broker/v1/env" | awk -F'\t' 'NR == 1 && $1 == "machine" { print $2 }')
[ -n "$machine" ] || { echo "vp is installed, but the broker at $broker does not recognize this machine: $(curl -sS --cacert "$cacert" ${auth:+-H "$auth"} "$broker/v1/env")" >&2; exit 1; }
VP_SCHEMA=/dev/null /usr/local/bin/vp run -- curl -sS -o /dev/null https://pypi.org/simple/ ||
  { echo "vp is installed, but a request through the proxy at $proxy failed" >&2; exit 1; }
echo "vp is set up: this is machine $machine on broker $broker, proxy $proxy."
[ -f "$tok" ] && echo "Its token is in $tok. To upgrade or reinstall vp later, even on a rebuilt computer that kept only $tok: curl -sS${pin:+ --pinnedpubkey 'sha256//$pin' -k} -H \"Authorization: Bearer \$(cat $tok)\" $broker/v1/install | sh"
echo "vp-$build, sha256 $got."
echo "Proxy CA /etc/vp/ca.crt, sha256 $(sha256 /etc/vp/ca.crt) (compare with the broker's)."
echo "Run programs with: vp run -- <command>. See what this machine can use: vp list"
echo "For agents: /etc/vp/AGENTS.md explains vp list and its errors; it is also in ~/.claude/CLAUDE.md, ~/.codex/AGENTS.md and ~/.config/amp/AGENTS.md."
