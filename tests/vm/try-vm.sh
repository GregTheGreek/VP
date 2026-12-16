#!/usr/bin/env bash
set -uo pipefail
cd "$(dirname "$0")/.."
export PATH="$HOME/.local/bin:$PATH" BOXD_TOKEN="${BOXD_TOKEN:-${BOXD_API_KEY:-}}"
[[ -n "$BOXD_TOKEN" ]] || { echo "set BOXD_TOKEN or BOXD_API_KEY to a boxd API key" >&2; exit 1; }
command -v boxd >/dev/null || { echo "install the boxd CLI first" >&2; exit 1; }
dist=${VP_DIST:-../target/broker-builds}
[[ -f $dist/vp-broker-linux-x86_64 && -f ../install/broker-builds.sha256 ]] || { echo "no broker builds in $dist or no ../install/broker-builds.sha256: run install/release.sh, or set VP_DIST" >&2; exit 1; }

sfx=${VP_VMS:-$(openssl rand -hex 3)}
try=vp-try-$sfx real=vp-tryreal-$sfx
tmp=$(mktemp -d)
on() { local m=$1; shift; boxd machine exec "$m" -- bash -c "$*" 2>&1; }
down() {
  rm -rf "$tmp"
  if [[ "${KEEP:-}" == 1 ]]; then echo "VMs kept: VP_VMS=$sfx ./vm/try-vm.sh to reuse them"; return; fi
  for m in $try $real; do boxd machine rm "$m" -y >/dev/null 2>&1; done
}
trap down EXIT

fail=0
check() {
  if [[ "$3" == "$2" ]]; then echo "PASS  $1"; else echo "FAIL  $1: expected '$2', got '$3'"; fail=1; fi
}
has() {
  if [[ "$3" == *"$2"* ]]; then echo "PASS  $1"; else echo "FAIL  $1: no '$2' in: $(tail -c 600 <<<"$3")"; fail=1; fi
}

echo "VMs: $try $real"
source ./vm/boxd-vms.sh
vms_new --delete-after 2h $try $real && wg_star $real $try || exit 1
rip=$(vm_ip $real) || exit 1

(cd .. && git ls-files -co --exclude-standard -z | tar --null -T - -czf "$tmp/repo.tgz")
tar -czf "$tmp/dist.tgz" -C "$dist" . -C "$PWD/../install" broker-builds.sha256
for m in $try $real; do
  for f in repo.tgz dist.tgz; do
    size=$(wc -c <"$tmp/$f")
    for _ in 1 2 3 4; do
      boxd machine cp "$tmp/$f" "$m:/tmp/$f" >/dev/null 2>&1
      [[ "$(on $m "wc -c </tmp/$f" | tail -1)" == "$size" ]] && break
    done
  done
  on $m "rm -rf ~/vp ~/dist && mkdir -p ~/vp ~/dist && tar -xzf /tmp/repo.tgz -C ~/vp && tar -xzf /tmp/dist.tgz -C ~/dist && mv ~/dist/broker-builds.sha256 ~/vp/install/" >/dev/null
done

key=sk-try-$(openssl rand -hex 16)
ref=aws:fixture/try-smoke
swapped() {
  local path=$3 n
  for _ in 1 2 3 4 5; do
    on $1 "vp run -- sh -c 'curl -s -o /dev/null -H \"Authorization: Bearer \$SMOKE\" https://httpbin.org/anything/$path'" >/dev/null
    sleep 1
    n=$(on $2 "vp audit | awk -F'\t' '\$4 == \"swapped\" && index(\$5, \"/anything/$path\")' | wc -l" | tail -1)
    [[ $n =~ ^[1-9] ]] && { echo swapped; return; }
    sleep 3
  done
  echo "not swapped"
}
t0=$SECONDS
on $try "~/vp/install/broker.sh --dist ~/dist --network local --yes >/tmp/install.log 2>&1 || { tail -20 /tmp/install.log; exit 1; }; tail -1 /tmp/install.log" >"$tmp/install.out"
mock_aws_sm $try try-smoke=$key try-owned=MOCK-try-owned try-other=MOCK-try-other
t1=$SECONDS
on $try "vp try smoke=$ref --host httpbin.org" >"$tmp/try.out"
t2=$SECONDS
first=$(swapped $try $try first)
t3=$SECONDS
sed 's/^/  | /' "$tmp/install.out" "$tmp/try.out" | grep -vF "$key"
echo "      try: install line to the first swapped request on a fresh VM: $((t3 - t0)) s (install $((t1 - t0)) s, vp try $((t2 - t1)) s, first swap $((t3 - t2)) s)"
has "try: the install ends with the installer's result line for a local broker" "vp-setup: ok network=local" "$(cat "$tmp/install.out")"
has "try: vp try ends with its result line" "vp-try: ok machine=" "$(cat "$tmp/try.out")"
has "try: it says plainly that a same-machine broker is weaker, and why" "only the OS user boundary keeps it from your agents" "$(cat "$tmp/try.out")"
has "try: it warns that passwordless sudo voids that boundary" "warnings=same-machine,sudo-without-password" "$(cat "$tmp/try.out")"
has "try: it prints the one command that moves it to a real broker" "vp try move USER@BROKER" "$(cat "$tmp/try.out")"
check "try: vp try's output never shows the key" "0" "$(grep -cF "$key" "$tmp/try.out")"
check "try: a request through vp run is swapped by the proxy" "swapped" "$first"
check "try: what comes back to the program holds the placeholder, never the key" "ph_ 0" \
  "$(on $try "vp run -- sh -c 'curl -s -H \"Authorization: Bearer \$SMOKE\" https://httpbin.org/anything/echo' | jq -r .headers.Authorization | cut -c8-10; vp run -- sh -c 'curl -s -H \"Authorization: Bearer \$SMOKE\" https://httpbin.org/anything/echo' | grep -cF $key" | paste -sd' ')"
check "try: the password manager credential is in broker.env, which the user can't read; the proxy and vp serve run as vp" "denied denied vp vp" \
  "$(on $try "test -r /etc/vp/broker.env && echo readable || echo denied; ls /var/lib/vp >/dev/null 2>&1 && echo listed || echo denied; ps -o user= -C iron-proxy | sort -u; ps -o user= -C vp | grep -v root | sort -u" | paste -sd' ')"
check "try: vp run runs the agent as the user, with the placeholder, not the key" "$(on $try "id -un") ph_ 0" \
  "$(on $try "vp run -- id -un; vp run -- printenv SMOKE | cut -c1-3; vp run -- env | grep -cF $key" | paste -sd' ')"
has "try: vp list as the user is the machine's own view" "SMOKE" "$(on $try "vp list")"
ph=$(on $try "vp run -- printenv SMOKE")
check "try: another OS user on this computer gets nothing: no token for vp run, the placeholder refused at the proxy" "enrollment_required credential_no_client_credential" \
  "$(on $try "sudo useradd -m tryother 2>/dev/null; sudo -u tryother -H env VP_JSON=1 vp run -- true 2>&1 | jq -r .error; sudo -u tryother -H curl -s --cacert /etc/vp/ca.crt -x http://127.0.0.1:8080 -H 'Authorization: Bearer $ph' https://httpbin.org/anything | jq -r .error" | paste -sd' ')"
check "try: a provider key with --host keeps the preset's variable and rules, never any method on any path" "ANTHROPIC_API_KEY false" \
  "$(on $try "vp try anthropic=$ref --host httpbin.org >/dev/null 2>&1; vp list --json | jq -r '.granted[] | select(.secret == \"anthropic\" and .status == \"active\") | .var, (.allowed == \"any method on any path\")'" | paste -sd' ')"
check "try: --machine naming a machine the owner bound to an address doesn't widen it to any address" "10.9.9.9" \
  "$(on $try "vp machine add try-taken 10.9.9.9 >/dev/null 2>&1; vp try smoke=$ref --host httpbin.org --machine try-taken >/dev/null 2>&1; vp machine list | awk -F'\t' '\$1 == \"try-taken\" {print \$2}'; vp machine rm try-taken >/dev/null 2>&1" | tail -1)"
check "try: an any-address machine this computer's token isn't for is refused, not taken over" "1 enrollment" \
  "$(on $try "vp machine add try-any any >/dev/null 2>&1; vp try smoke=$ref --host httpbin.org --machine try-any 2>&1 | grep -c 'this computer.s token isn.t its'; vp machine list | awk -F'\t' '\$1 == \"try-any\" {print \$3}' | cut -d' ' -f1; vp machine rm try-any >/dev/null 2>&1" | paste -sd' ')"
check "try: a key that isn't a provider preset needs the host it goes to" "1" \
  "$(on $try "vp try smoke=$ref 2>&1 | grep -c 'name the host it is sent to with --host'")"
check "try: when a later step fails, vp try takes back the secret and machine it added" "1 0 0" \
  "$(on $try "vp try rollback=$ref --host 'x*y' --machine try-rollback 2>&1 | grep -c 'undone'; vp secret list | grep -c '^rollback'; vp machine list | grep -c '^try-rollback'" | paste -sd' ')"
check "try: a broker state the user can read is refused before anything is saved, whatever VP_STATE says" "1 0" \
  "$(on $try "sudo chmod 755 /var/lib/vp; VP_STATE=/nonexistent vp try readable=$ref --host httpbin.org 2>&1 | grep -c 'your agents could read its keys'; sudo chmod 700 /var/lib/vp; vp secret list | grep -c '^readable'" | paste -sd' ')"
check "try: a vp try that fails and is undone leaves an existing secret's source as it was" "aws:fixture/try-owned" \
  "$(on $try "vp secret add try-owned aws:fixture/try-owned >/dev/null 2>&1; vp try try-owned=$ref --host 'bad host!' --machine try-undo >/dev/null 2>&1; vp secret list | awk -F'\t' '\$1 == \"try-owned\" {print \$2}'; vp secret rm try-owned >/dev/null 2>&1" | tail -1)"
check "try: an existing secret with another source is refused up front, naming another name to use" "1" \
  "$(on $try "vp secret add try-other aws:fixture/try-other >/dev/null 2>&1; vp try try-other=$ref --host httpbin.org 2>&1 | grep -c 'already exists on this broker'; vp secret rm try-other >/dev/null 2>&1" | head -1)"
has "try: running vp try again re-enrolls and still swaps" "vp-try: ok" "$(on $try "vp try smoke=$ref --host httpbin.org")"
check "try: after the re-run, the new placeholder swaps" "swapped" "$(swapped $try $try rerun)"

on $real "~/vp/install/broker.sh --dist ~/dist --network private --ip $rip --yes >/tmp/install.log 2>&1 || tail -20 /tmp/install.log
  command -v sshd >/dev/null || sudo DEBIAN_FRONTEND=noninteractive apt-get -qq install -y openssh-server >/dev/null 2>&1
  sudo mkdir -p /run/sshd; sudo systemd-run --quiet --unit=try-sshd /usr/sbin/sshd -D -p 2222 -o ListenAddress=$rip; mkdir -p ~/.ssh; chmod 700 ~/.ssh" >"$tmp/real.out"
pub=$(on $try "test -f ~/.ssh/id_ed25519 || ssh-keygen -q -t ed25519 -N '' -f ~/.ssh/id_ed25519; cat ~/.ssh/id_ed25519.pub" | tail -1)
on $real "echo '$pub' >>~/.ssh/authorized_keys && chmod 600 ~/.ssh/authorized_keys" >/dev/null
user=$(on $real "id -un" | tail -1)
mock_aws_sm $real try-smoke=$key
bpub=$(on $try "sudo sha256sum /var/lib/vp/backup.pub" | cut -d' ' -f1)
bkey=$(on $try "grep -o 'vp-backup-key-1:[0-9a-f]*' /tmp/install.log | tee ~/backup.key" | tail -1)
oldca=$(on $try "sha256sum /etc/vp/ca.crt" | cut -d' ' -f1)
tip=$(vm_ip $try)
revoke_during_move=$(printf '%s\n' '#!/bin/sh' 'case "$*" in *"sudo sh -c"*) vp revoke "$(cat "$HOME/revoke.ph")" >/dev/null 2>&1; echo $? >"$HOME/revoke.rc" ;; esac' 'exec /usr/bin/ssh "$@"' | base64 -w0)
on $try "vp run -- printenv ANTHROPIC_API_KEY >~/revoke.ph; rm -f ~/revoke.rc; mkdir -p ~/bin && echo $revoke_during_move | base64 -d >~/bin/ssh && chmod 755 ~/bin/ssh" >/dev/null
on $try "printf '%s\\n' 'Host realbroker' '  HostName $rip' '  Port 2222' >>~/.ssh/config; ssh-keyscan -T 10 -p 2222 $rip 2>/dev/null >>~/.ssh/known_hosts; PATH=\$HOME/bin:\$PATH vp try move $user@realbroker --key ~/backup.key --yes; rm -f ~/bin/ssh" >"$tmp/move.out"
sed 's/^/  | /' "$tmp/move.out" | grep -vF "$key" | tail -15
has "try move: it ends with its result line" "vp-try-move: ok machine=" "$(cat "$tmp/move.out")"
check "try move: the try computer keeps no broker, no vault and no vp user" "gone gone gone" \
  "$(on $try "sudo test -e /var/lib/vp && echo kept || echo gone; sudo test -e /etc/vp/broker.env && echo kept || echo gone; id vp >/dev/null 2>&1 && echo kept || echo gone" | paste -sd' ')"
check "try move: the same machine token swaps through the real broker" "swapped" "$(swapped $try $real moved)"
check "try move: the real broker has the key, the grant and the machine, bound to the address it reached the broker from instead of any" "1 $tip 1" \
  "$(on $real "vp secret list | grep -c '^smoke'; vp machine list | awk -F'\t' '\$1 == \"$try\" {print \$2}'; vp list | awk -F'\t' '\$4 == \"SMOKE\" && \$8 !~ /revoked|expired/' | wc -l" | paste -sd' ')"
check "try move: the real broker's backups now encrypt to the try computer's backup key, and no private key is on it" "$bpub absent" \
  "$(on $real "sudo sha256sum /var/lib/vp/backup.pub | cut -d' ' -f1; sudo grep -rlF '${bkey#*:}' /var/lib/vp /etc/vp 2>/dev/null | grep -q . && echo present || echo absent" | paste -sd' ')"
check "try move: the real broker made a new proxy CA, and the moved machine trusts that one" "new same" \
  "$(on $real "sha256sum /var/lib/vp/ca/ca.crt 2>/dev/null || sudo sha256sum /var/lib/vp/ca/ca.crt" | cut -d' ' -f1 | { read -r c; [[ $c != "$oldca" ]] && echo new || echo old; [[ $c == "$(on $try "sha256sum /etc/vp/ca.crt" | cut -d' ' -f1)" ]] && echo same || echo different; } | paste -sd' ')"
check "try move: no upload is left in the real broker's temp directories" "0" "$(on $real "sudo find /tmp -maxdepth 2 -name backup -newer /tmp/install.log | wc -l")"
check "try move: a revoke on this computer after the backup is refused or carried to the real broker, never lost" "consistent" \
  "$(rc=$(on $try "cat ~/revoke.rc" | tail -1); n=$(on $real "vp list | awk -F'\t' '\$4 == \"ANTHROPIC_API_KEY\" && \$8 !~ /revoked|expired/' | wc -l" | tail -1)
     { [[ $rc == 0 && $n == 0 ]] || [[ $rc =~ ^[1-9] && $n == 1 ]]; } && echo consistent || echo "revoke exit $rc, still active on the real broker: $n")"
before_secrets=$(on $real "vp secret list | cut -f1 | sort | paste -sd' '" | tail -1)
on $try "~/vp/install/broker.sh --dist ~/dist --network local --yes >/tmp/install2.log 2>&1 && grep -o 'vp-backup-key-1:[0-9a-f]*' /tmp/install2.log >~/backup.key" >/dev/null || exit 1
mock_aws_sm $try >/dev/null
on $try "vp try smoke2=$ref --host httpbin.org >/dev/null 2>&1" >/dev/null || exit 1
slow_genrsa=$(printf '%s\n' '#!/bin/sh' '[ "$1" != genrsa ] || { touch /tmp/try-move-genrsa; sleep 20; }' 'exec /usr/bin/openssl "$@"' | base64 -w0)
drop_ssh=$(printf '%s\n' '#!/bin/sh' 'case "$*" in *"sudo sh -c"*) /usr/bin/ssh "$@" & p=$!; sleep 8; kill -9 $p; wait $p; exit 255;; esac' 'exec /usr/bin/ssh "$@"' | base64 -w0)
on $real "echo $slow_genrsa | base64 -d | sudo tee /usr/local/sbin/openssl >/dev/null && sudo chmod 755 /usr/local/sbin/openssl" >/dev/null
on $try "mkdir -p ~/bin && echo $drop_ssh | base64 -d >~/bin/ssh && chmod 755 ~/bin/ssh" >/dev/null
on $try "PATH=\$HOME/bin:\$PATH vp try move $user@realbroker --key ~/backup.key --force --yes" >"$tmp/drop.out" 2>&1
for _ in $(seq 45); do
  st=$(on $real "systemctl is-active vp vp-proxy | paste -sd' '" | tail -1)
  [[ $st == "active active" ]] && break
  sleep 2
done
check "try move: the dropped session reached CA regeneration" "0" "$(on $real "test -f /tmp/try-move-genrsa; echo \$?" | tail -1)"
check "try move: an ssh drop during the restore leaves the real broker running" "active active" "$st"
check "try move: and holding the state it had before, not the half-restored one" "$before_secrets" "$(on $real "vp secret list | cut -f1 | sort | paste -sd' '" | tail -1)"
check "try move: and the try computer keeps its broker" "active" "$(on $try "systemctl is-active vp" | tail -1)"
on $real "sudo rm -f /usr/local/sbin/openssl" >/dev/null
on $try "rm -f ~/bin/ssh" >/dev/null

on $try "sudo nsenter -t 1 -m -- mount --bind /var/lib/vp/ca /var/lib/vp/ca" >/dev/null || exit 1
check "try move: the busy mount persists across remote exec sessions" "0" "$(on $try "sudo mountpoint -q /var/lib/vp/ca; echo \$?" | tail -1)"
on $try "vp try move $user@realbroker --key ~/backup.key --force --yes" >"$tmp/stuck.out" 2>&1
sed 's/^/  | /' "$tmp/stuck.out" | grep -vF "$key" | tail -6
has "try move: a broker that can't be removed from this computer is reported, not called ok" "removing this computer's broker failed" "$(cat "$tmp/stuck.out")"
check "try move: and no result line claims the move finished" "0" "$(grep -c 'vp-try-move: ok' "$tmp/stuck.out")"
exit $fail
