#!/usr/bin/env bash
set -uo pipefail
cd "$(dirname "$0")/.."
export PATH="$HOME/.local/bin:$PATH" BOXD_TOKEN="${BOXD_TOKEN:-${BOXD_API_KEY:-}}"
[[ -n "$BOXD_TOKEN" ]] || { echo "set BOXD_TOKEN or BOXD_API_KEY to a boxd API key" >&2; exit 1; }
command -v boxd >/dev/null || { echo "install the boxd CLI first" >&2; exit 1; }
vp=../target/release/vp
key=${VP_BACKUP_KEY:-${XDG_CONFIG_HOME:-$HOME/.config}/vp/tests-backup.key}
if [[ ! -f .state/backup.pub ]]; then mkdir -p "$(dirname "$key")"; (umask 077; $vp backup init 2>/dev/null >"$key") || exit 1; fi
[[ -s $key ]] || { echo "set VP_BACKUP_KEY to the private key of .state/backup.pub" >&2; exit 1; }

vm=${VP_VM:-vp-restore-$(openssl rand -hex 3)}
[[ -n ${VP_VM:-} ]] && KEEP=1
tmp=$(mktemp -d)
down() {
  rm -rf "$tmp"
  $vp revoke --machine bk-other >/dev/null 2>&1
  $vp machine rm bk-other >/dev/null 2>&1
  if [[ "${KEEP:-}" == 1 ]]; then echo "VM kept: $vm"; else boxd machine rm "$vm" -y >/dev/null 2>&1; fi
}
trap down EXIT
on() { local m=$1; shift; boxd machine exec "$m" -- bash -c "$*" 2>&1; }
echo "VM: $vm"
boxd machine get "$vm" --json >/dev/null 2>&1 || boxd machine new "$vm" --isolated --no-ssh --delete-after 2h --json >/dev/null 2>"$tmp/new.err" &
fail=0
check() {
  if [[ "$3" == "$2" ]]; then echo "PASS  $1"; else echo "FAIL  $1: expected '$2', got '$3'"; fail=1; fi
}

cat >"$tmp/req.sh" <<'EOF'
req() {
  local out
  for _ in 1 2 3 4; do
    out=$(curl -s -m 30 ${3:+--interface "$3"} ${4:+--proxy-user "vp:$4"} --cacert "$1" -x http://127.0.0.1:8080 -X POST \
      -H "Authorization: Bearer $2" -w '\n%{http_code}' https://httpbin.org/anything/openai/v1/chat)
    [[ ${out##*$'\n'} == 429 ]] || break
    sleep 3
  done
  printf '%s' "$out" | python3 -c '
import json, sys
body, code = sys.stdin.read().rsplit("\n", 1)
try: j = json.loads(body)
except ValueError: j = {}
print(code, j.get("error") or j.get("headers", {}).get("Authorization", ""))'
}
EOF
source "$tmp/req.sh"
cp .state/ca/ca.crt "$tmp/ca.crt"

real=$(cat .state/vault/mock-openai-key)
$vp machine add bk-other 127.0.0.2 >/dev/null
$vp machine token bk-other --write "$tmp/bk-other.token" >/dev/null
tok_other=$(cat "$tmp/bk-other.token") tok_local=$(cat .state/machine-token)
grant() { $vp grant mock-openai-key --host httpbin.org --path '/anything/openai/*' "$@" 2>/dev/null | cut -d= -f2; }
ph_bound=$(grant --machine bk-other)
ph_rev=$(grant --machine local)
check "old broker: bound placeholder swapped from its machine, which sees only its placeholder echoed back" "200 Bearer $ph_bound" "$(req "$tmp/ca.crt" "$ph_bound" 127.0.0.2 "$tok_other")"
check "old broker: bound placeholder rejected from another machine" "403 credential_wrong_machine" "$(req "$tmp/ca.crt" "$ph_bound" "" "$tok_local")"
req "$tmp/ca.crt" "$ph_rev" "" "$tok_local" >/dev/null
$vp revoke "$ph_rev" >/dev/null
check "old broker: revoked placeholder fails loudly" "403 credential_revoked" "$(req "$tmp/ca.crt" "$ph_rev" "" "$tok_local")"
sleep 1
$vp list | cut -f1-9 >"$tmp/list"
$vp list | awk -F'\t' '$2 == "bk-other" || $8 == "revoked" {print $1, $8}' >"$tmp/status"
$vp audit --grant "$ph_bound" >"$tmp/audit.bound"
$vp audit --grant "$ph_rev" >"$tmp/audit.rev"
$vp backup "$tmp/broker.vpbak" || exit 1

wait
boxd machine get "$vm" --json >/dev/null 2>&1 || { echo "creating $vm failed:"; cat "$tmp/new.err"; exit 1; }
ready() { on $vm "getent hosts github.com && getent hosts sh.rustup.rs && getent hosts go.dev" >/dev/null; }
for _ in $(seq 150); do ready && break; sleep 2; done
ready || { echo "$vm is not ready:"; on $vm "getent hosts github.com sh.rustup.rs go.dev" | tail -3; exit 1; }
(cd .. && git ls-files -co --exclude-standard -z | tar --null -T - -czf "$tmp/repo.tgz")
for f in repo.tgz broker.vpbak req.sh ca.crt; do
  boxd machine cp "$tmp/$f" "$vm:/tmp/$f" >/dev/null 2>"$tmp/cp.err" || { echo "copying $f to $vm failed:"; cat "$tmp/cp.err"; exit 1; }
done
boxd machine cp "$key" "$vm:/tmp/backup.key" >/dev/null 2>"$tmp/cp.err" || { echo "copying the backup key to $vm failed:"; cat "$tmp/cp.err"; exit 1; }
check "new broker: a fresh VM with no broker state" "fresh" \
  "$(on $vm "mkdir -p ~/vp && tar -xzf /tmp/repo.tgz -C ~/vp && test ! -e ~/vp/tests/.state && echo fresh")"
for _ in 1 2 3 4 5; do
  on $vm "{ [ -x ~/.cargo/bin/cargo ] || curl -sSf https://sh.rustup.rs | sh -s -- -y -q --profile minimal >/dev/null; } &&
    cd ~/vp && ~/.cargo/bin/cargo build -q --release --features vp/fake-store && echo built" | tail -3 >"$tmp/build"
  grep -qx built "$tmp/build" && break
  sleep 5
done
grep -qx built "$tmp/build" || { cat "$tmp/build"; exit 1; }
echo "--- vp restore on $vm"
on $vm "cd ~/vp/tests && ../target/release/vp restore /tmp/broker.vpbak --key /tmp/backup.key; rm -f /tmp/backup.key"
echo "---"
for _ in 1 2 3 4 5; do on $vm "~/vp/tests/setup.sh" | tail -1 | tee "$tmp/setup"; grep -q '^Ready' "$tmp/setup" && break; sleep 5; done
on $vm "cd ~/vp/tests && setsid nohup ./start.sh >/tmp/broker.log 2>&1 </dev/null &
  for _ in \$(seq 40); do grep -q 'tunnel proxy starting' /tmp/broker.log && break; sleep 0.5; done" >/dev/null
on $vm "grep -q 'tunnel proxy starting' /tmp/broker.log" >/dev/null || { echo "the restored broker did not start:"; on $vm "tail /tmp/broker.log"; exit 1; }

nvp() { on $vm "cd ~/vp/tests && ../target/release/vp $*"; }
nreq() { on $vm "source /tmp/req.sh; req /tmp/ca.crt $*"; }
check "new broker: same grants" "" "$(diff "$tmp/list" <(nvp list | cut -f1-9))"
check "new broker: same grant statuses" "$(cat "$tmp/status")" "$(nvp list | awk -F'\t' '$2 == "bk-other" || $8 == "revoked" {print $1, $8}')"
check "new broker: same vault value" "$real" "$(on $vm "cat ~/vp/tests/.state/vault/mock-openai-key")"
check "new broker: a machine's existing CA certificate still trusts it" "200 Bearer ph_fixture_openai_7f3a9c4e8b21d605" "$(nreq ph_fixture_openai_7f3a9c4e8b21d605 "''" "\$(cat ~/vp/tests/.state/machine-token)")"
check "new broker: bound placeholder swapped from its machine, which sees only its placeholder echoed back" "200 Bearer $ph_bound" "$(nreq "$ph_bound" 127.0.0.2 "$tok_other")"
check "new broker: bound placeholder rejected from another machine" "403 credential_wrong_machine" "$(nreq "$ph_bound" "''" "\$(cat ~/vp/tests/.state/machine-token)")"
check "new broker: revoked placeholder still fails loudly" "403 credential_revoked" "$(nreq "$ph_rev" "''" "\$(cat ~/vp/tests/.state/machine-token)")"
sleep 1
for g in bound rev; do
  ph=ph_$g
  n=$(wc -l <"$tmp/audit.$g")
  check "new broker: the old audit timeline survives ($g grant, $((n - 1)) events)" "" \
    "$(diff "$tmp/audit.$g" <(nvp audit --grant "${!ph}" | head -n "$n"))"
done
timeline() { nvp audit --grant "$1" | awk -F'\t' 'NR > 1 {print $4 "@" $3}' | paste -sd' '; }
check "new broker: requests after the restore join the bound grant's timeline" \
  "issued@bk-other swapped@bk-other rejected:wrong_machine@local swapped@bk-other rejected:wrong_machine@local" "$(timeline "$ph_bound")"
check "new broker: revoked grant's timeline continues" \
  "issued@local swapped@local revoked@local rejected:revoked@local rejected:revoked@local" "$(timeline "$ph_rev")"

echo
echo "Restored broker's audit for the bound grant:"
nvp audit --grant "$ph_bound" | column -t -s $'\t'
[[ $fail == 0 ]] || { echo; echo "broker log tail:"; on $vm "tail -20 /tmp/broker.log"; }
exit $fail
