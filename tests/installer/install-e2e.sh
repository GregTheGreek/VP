#!/usr/bin/env bash
set -uo pipefail
cd "$(dirname "$0")/.."
export PATH="$HOME/.local/bin:$PATH" BOXD_TOKEN="${BOXD_TOKEN:-${BOXD_API_KEY:-}}"
[[ -n "$BOXD_TOKEN" ]] || { echo "set BOXD_TOKEN or BOXD_API_KEY to a boxd API key" >&2; exit 1; }
command -v boxd >/dev/null || { echo "install the boxd CLI first" >&2; exit 1; }

sfx=${VP_VMS:-$(openssl rand -hex 3)}
broker=vp-ibroker-$sfx a=vp-imachine-$sfx x=vp-istranger-$sfx
tmp=$(mktemp -d)
on() { local m=$1; shift; boxd machine exec "$m" -- bash -c "$*" 2>&1; }
down() {
  rm -rf "$tmp"
  if [[ "${KEEP:-}" == 1 ]]; then echo "VMs kept: VP_VMS=$sfx ./installer/install-e2e.sh to reuse them"; return; fi
  for m in $broker $a $x; do boxd machine rm "$m" -y >/dev/null 2>&1; done
}
trap down EXIT

echo "VMs: $broker $a $x"
source ./vm/boxd-vms.sh
vms_new --delete-after 3h $broker $a $x && wg_star $broker $a $x || exit 1
ip_of() { vm_ip "$1" || exit 1; }
bip=$(ip_of $broker) && aip=$(ip_of $a) && xip=$(ip_of $x) || exit 1
echo "WireGuard IPs: broker $bip, machine $aip, stranger $xip"

fail=0
check() {
  if [[ "$3" == "$2" ]]; then echo "PASS  $1"; else echo "FAIL  $1: expected '$2', got '$3'"; fail=1; fi
}
has() {
  if [[ "$3" == *"$2"* ]]; then echo "PASS  $1"; else echo "FAIL  $1: no '$2' in: $(tail -c 600 <<<"$3")"; fail=1; fi
}

../install/build-dist.sh "$tmp/dist" >"$tmp/dist.log" 2>&1 &
dist_pid=$!

(cd .. && git ls-files -co --exclude-standard -z | tar --null -T - -czf "$tmp/repo.tgz")
size=$(wc -c <"$tmp/repo.tgz")
for _ in 1 2 3 4; do
  boxd machine cp "$tmp/repo.tgz" "$broker:/tmp/repo.tgz" >/dev/null 2>&1
  [[ "$(on $broker "wc -c </tmp/repo.tgz" | tail -1)" == "$size" ]] && break
done
on $broker "rm -rf ~/vp && mkdir -p ~/vp && tar -xzf /tmp/repo.tgz -C ~/vp && for i in 1 2 3; do
  ~/vp/install/broker.sh --ip $bip >/tmp/broker-install.log 2>&1 && break; echo \"broker.sh failed (try \$i): \$(tail -3 /tmp/broker-install.log)\"; done; cat /tmp/broker-install.log" >"$tmp/broker.out"
sed 's/^/  | /' "$tmp/broker.out"
check "broker: services enabled and active" "enabled enabled active active" \
  "$(on $broker "systemctl is-enabled vp-proxy vp; systemctl is-active vp-proxy vp" | paste -sd' ')"
check "broker: services run as the vp user" "vp vp" \
  "$(on $broker "ps -o user= -C iron-proxy; ps -o user= -C vp" | grep -v '^root' | sort -u | paste -sd' ' | sed 's/^vp$/vp vp/')"
check "broker: state is private to vp" "700 vp" "$(on $broker "sudo stat -c '%a %U' /var/lib/vp")"
check "broker: listeners on the given address, management and owner page on loopback" \
  "$bip:8080 127.0.0.1:9090 127.0.0.1:9092 $bip:9094 127.0.0.1:9095" \
  "$(on $broker "sudo ss -ltnH" | awk '{print $4}' | grep -E ':(8080|9090|9092|9093|9094|9095)$' | sort -t: -k2 -n | paste -sd' ')"
check "broker: owner page answers on loopback with its token" "200" \
  "$(on $broker "curl -s -o /dev/null -w '%{http_code}' -H \"Authorization: Bearer \$(sudo cat /var/lib/vp/ui-token)\" http://127.0.0.1:9095/api/state")"

check "broker: the pairing line run on the broker itself refuses, leaving the broker's vp command as it was" "1 1" \
  "$(on $broker "curl -sS 'http://$bip:9094/v1/install?pair' | sh 2>&1" | grep -c 'This computer is the vp broker') $(on $broker "grep -c 'sudo --preserve-env' /usr/local/bin/vp")"

install_cmd="curl -sS http://$bip:9094/v1/install | sh"
has "machine, unregistered: installer refused" "403" "$(on $a "curl -sS -w '%{http_code}' http://$bip:9094/v1/install")"
has "machine, unregistered: the refusal names the command" "vp machine add <name> $aip" "$(on $a "curl -sS http://$bip:9094/v1/install")"

cat >"$tmp/status.json" <<EOF
{"Self": {"HostName": "$broker", "DNSName": "$broker.example.ts.net.", "TailscaleIPs": ["$bip"], "Tags": ["tag:agent"]},
 "Peer": {
  "nodekey:a": {"HostName": "$a", "DNSName": "$a.example.ts.net.", "TailscaleIPs": ["$aip"], "Tags": ["tag:agent"]},
  "nodekey:x": {"HostName": "$x", "DNSName": "$x.example.ts.net.", "TailscaleIPs": ["$xip"]}}}
EOF
boxd machine cp "$tmp/status.json" "$broker:/tmp/status.json" >/dev/null 2>&1
imported=$(on $broker "vp machine import --yes - </tmp/status.json")
sed 's/^/  | /' <<<"$imported"
check "broker: import registered only the tagged machine" "$a	$aip" "$(on $broker "vp machine list" | cut -f1,2)"
code=$(grep -m1 -oE 'vpe_[0-9a-f]+' <<<"$imported")
check "broker: import prints the machine's one-time enrollment code and the installer line" "1" \
  "$(grep -c "curl -sS -H 'Authorization: Bearer $code' http://$bip:9094/v1/install | sh" <<<"$imported")"
check "machine, registered: the installer needs the code" "401" "$(on $a "curl -s -o /dev/null -w '%{http_code}' http://$bip:9094/v1/install")"
install_cmd="curl -sS -H 'Authorization: Bearer $code' http://$bip:9094/v1/install | sh"
plain_cmd="curl -sS http://$bip:9094/v1/install | sh"

out=$(on $a "$install_cmd")
sed 's/^/  | /' <<<"$out"
has "machine: installer finished" "vp is set up: this is machine $a" "$out"
has "machine: the installer enrolled the machine" "enrolled: this is machine $a" "$out"
tok=$(on $a "cat ~/.config/vp/token")
check "machine: its token, private to the user" "vpm_ 600" "${tok:0:4} $(on $a "stat -c %a ~/.config/vp/token")"
check "broker: keeps only the token's hash" "0 1 token" \
  "$(on $broker "sudo grep -c $tok /var/lib/vp/machines.tsv") $(on $broker "sudo grep -c $(printf %s "$tok" | sha256sum | cut -c1-64) /var/lib/vp/machines.tsv") $(on $broker "vp machine list" | cut -f3)"
has "machine: the code works once" "already used" "$(on $a "$install_cmd; echo exit \$?")"
auth="-H \"Authorization: Bearer $tok\""
install_cmd="curl -sS $auth http://$bip:9094/v1/install | sh"
check "machine: CA matches the broker's" "$(on $broker "sudo sha256sum /var/lib/vp/ca/ca.crt" | cut -d' ' -f1)" "$(on $a "sha256sum /etc/vp/ca.crt" | cut -d' ' -f1)"
check "machine: system trust store untouched" "no" "$(on $a "grep -rlq 'vp CA' /etc/ssl/certs/ && echo yes || echo no")"
has "stranger: vp binary refused" "403" "$(on $x "curl -sS -o /dev/null -w '%{http_code}' 'http://$bip:9094/v1/vp?build=linux-x86_64'")"
has "stranger: installer fails with the reason" "not a registered machine. On the broker, run" "$(on $x "$plain_cmd; echo exit \$?")"
has "stranger: installer exits non-zero" "exit 1" "$(on $x "$plain_cmd; echo exit \$?")"

sums=$(on $broker "cat /usr/local/lib/vp/dist/SHA256SUMS")
wait $dist_pid || { echo "build-dist.sh here failed:"; tail -5 "$tmp/dist.log"; }
check "builds: broker's SHA256SUMS equal a build here (reproducible)" "$(cat "$tmp/dist/SHA256SUMS" 2>&1)" "$sums"
check "builds: four platforms" "vp-darwin-arm64 vp-darwin-x86_64 vp-linux-aarch64 vp-linux-x86_64" "$(awk '{print $2}' <<<"$sums" | paste -sd' ')"
check "builds: each served as listed" "$sums" \
  "$(on $a "for b in darwin-arm64 darwin-x86_64 linux-aarch64 linux-x86_64; do echo \"\$(curl -sS $auth 'http://$bip:9094/v1/vp?build='\$b | sha256sum | cut -d' ' -f1)  vp-\$b\"; done")"
check "builds: anything else is 404" "404 404" \
  "$(on $a "curl -s -o /dev/null -w '%{http_code} ' $auth 'http://$bip:9094/v1/vp?build=../vp'; curl -s -o /dev/null -w '%{http_code}' $auth http://$bip:9094/v1/vp")"
check "broker: runs its own full build, not the machine client" "$(sha256sum "$tmp/dist/vp-broker-linux-x86_64" | cut -d' ' -f1) 0" \
  "$(on $broker "sha256sum /usr/local/lib/vp/vp" | cut -d' ' -f1) $(grep -c vp-broker <<<"$sums")"
check "broker: the licence and third-party notices ship with it, readable" "644 644 1 1" \
  "$(on $broker "stat -c %a /usr/local/lib/vp/LICENSE /usr/local/lib/vp/THIRD_PARTY_NOTICES | paste -sd' ' -; grep -c '^ *Apache License$' /usr/local/lib/vp/LICENSE; grep -c '^iron-proxy v' /usr/local/lib/vp/THIRD_PARTY_NOTICES" | paste -sd' ' -)"
check "broker: serves machines only the client" "0" "$(on $broker "ls /usr/local/lib/vp/dist | grep -c broker")"
has "machine: the client refuses owner commands" "grant: not a command on this machine" "$(on $a "vp grant x --machine y --provider aws 2>&1")"
check "machine: the client's help names no owner command or provider" "0" \
  "$(on $a "vp --help" | grep -ciE 'vp (grant|secret|revoke|machine|providers|connect|allow|serve|backup)|provider|aws')"
check "machine: no preset data in the client" "0" "$(on $a "grep -c -a -e api.openai.com -e api.anthropic.com -e amazonaws -e AKIAVP /usr/local/lib/vp/vp")"
check "broker: the owner's vp still has the presets" "1" "$(on $broker "vp providers" | grep -c '^anthropic')"
has "machine: got the static build" "statically linked" "$(on $a "file -L /usr/local/lib/vp/vp")"
has "machine: installer names the build and checksum" "vp-linux-x86_64, sha256 $(awk '$2 == "vp-linux-x86_64" {print $1}' <<<"$sums")" "$out"
before=$(on $a "sha256sum /usr/local/lib/vp/vp")
bad=$(on $a "curl -sS $auth http://$bip:9094/v1/install | sed 's/[0-9a-f]\{64\}  vp-linux-x86_64/$(printf '0%.0s' {1..64})  vp-linux-x86_64/' | sh; echo exit \$?")
has "machine: wrong checksum refused" "expected 0000" "$bad"
has "machine: wrong checksum exits non-zero" "exit 1" "$bad"
check "machine: wrong checksum leaves vp as it was" "$before" "$(on $a "sha256sum /usr/local/lib/vp/vp")"
boxd machine cp "$broker:/usr/local/lib/vp/vp" "$tmp/vp-full" >/dev/null 2>&1 && boxd machine cp "$tmp/vp-full" "$a:/tmp/vp-full" >/dev/null 2>&1
on $a "sudo install -m 755 /tmp/vp-full /usr/local/lib/vp/vp" >/dev/null
check "upgrade: an old machine has the full vp" "1" "$(on $a "vp --help 2>&1" | grep -c '^  vp providers')"
up=$(on $a "$install_cmd")
has "upgrade: the token's upgrade line finishes" "vp is set up: this is machine $a" "$up"
check "upgrade: now the client, token kept, vp list works" "$before 0 $tok machine $a" \
  "$(on $a "sha256sum /usr/local/lib/vp/vp") $(on $a "vp --help" | grep -c 'vp grant') $(on $a "cat ~/.config/vp/token") $(on $a "vp list --json" | jq -r '"\(.view) \(.machine)"')"
on $a "sudo docker run --privileged --rm tonistiigi/binfmt --install arm64" >/dev/null
machine_in() {
  local build=$1; shift
  local out2; out2=$(on $a "for i in 1 2 3; do sudo docker pull -q $* >/dev/null && break; sleep 5; done
    sudo docker run --rm --network host -u 0 $* sh -c '$install_cmd'")
  has "machine in $*: installer finished" "vp is set up: this is machine $a" "$out2"
  has "machine in $*: got $build" "vp-$build, sha256 $(awk -v f="vp-$build" '$2 == f {print $1}' <<<"$sums")" "$out2"
}
machine_in linux-x86_64 centos:7
machine_in linux-aarch64 --platform linux/arm64 curlimages/curl

real_script=MOCK-script-$(openssl rand -hex 8) real_openai=MOCK-openai-$(openssl rand -hex 8) real_anthropic=MOCK-anthropic-$(openssl rand -hex 8)
mock_aws_sm $broker mock-script=$real_script mock-openai=$real_openai mock-anthropic=$real_anthropic | sed 's/^/  | /'
on $broker "for s in openai anthropic script; do vp secret add mock-\$s aws:fixture/mock-\$s; done" | sed 's/^/  | /'
ph() { on $broker "vp grant $*" | grep -m1 -oE 'ph_[A-Za-z0-9_]+'; }
p_script=$(ph mock-script --machine $a --var API_TOKEN --host httpbin.org --path "'/anything/*'")
p_claude=$(ph mock-anthropic --machine $a --provider anthropic)
p_codex=$(ph mock-openai --machine $a --provider openai)
echo "grants: script $p_script, claude $p_claude, codex $p_codex"

py='import json, os, sys, urllib.request
req = urllib.request.Request("https://httpbin.org/anything/" + (sys.argv[1:] or ["demo"])[0], headers={"Authorization": "Bearer " + os.environ["API_TOKEN"]})
print(json.load(urllib.request.urlopen(req))["headers"]["Authorization"].replace(os.environ["API_TOKEN"], "<placeholder>"))'
on $a "cat >~/demo.py" <<<"$py" >/dev/null
swapped_row() {
  for _ in $(seq 10); do
    on $broker "vp audit --grant $1" | grep -qF "$(printf '\tswapped\tGET httpbin.org/anything/%s\t200' "$2")" && { echo swapped; return; }
    sleep 1
  done
  echo "no swapped row for /anything/$2"
}
demo() { local m=swap-$(openssl rand -hex 4); echo "$(on $a "timeout 60 vp run -- python3 demo.py $m") $(swapped_row "$1" $m)"; }
check "script: placeholder in its environment" "$p_script" "$(on $a "vp run -- printenv API_TOKEN")"
check "script: swapped upstream, and the echo brings back only its placeholder" "Bearer <placeholder> swapped" "$(demo "$p_script")"
on $a "timeout 60 vp run -- python3 demo.py" >/dev/null

claude=$(on $a "timeout 120 vp run -- env CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1 claude -p 'say hi'")
echo "  | claude: $(tail -1 <<<"$claude" | cut -c1-160)"
on $a "mkdir -p ~/.codex && cat >>~/.codex/config.toml" <<'EOF' >/dev/null

[model_providers.openai-vp]
name = "OpenAI through vp"
base_url = "https://api.openai.com/v1"
env_key = "OPENAI_API_KEY"
wire_api = "responses"
EOF
codex=$(on $a "cd /tmp && timeout 120 vp run -- codex exec -c model_provider=openai-vp --skip-git-repo-check 'say hi'")
echo "  | codex: $(grep -m1 -iE 'error|401|unauthori' <<<"$codex" | cut -c1-160)"
audit() { on $broker "vp audit --grant $1" | awk -F'\t' -v ev="$2" -v m="${3:-}" '$4 == ev && index($5, m) == 1 {print $3, $5, $6}' | sort -u | head -1; }
check "Claude Code: x-api-key swapped (Anthropic's 401 for the mock key)" "$a POST api.anthropic.com/v1/messages 401" \
  "$(audit "$p_claude" swapped POST | sed 's/?[^ ]*//')"
check "Claude Code: none of its requests fell outside the anthropic preset" "" "$(audit "$p_claude" rejected:outside_rules)"
check "Codex: Authorization swapped (OpenAI's 401 for the mock key)" "$a POST api.openai.com/v1/responses 401" \
  "$(audit "$p_codex" swapped)"
check "script: audit row" "$a GET httpbin.org/anything/demo 200" "$(audit "$p_script" swapped)"

on $broker "printf 'VP_LOG_MAX=8K\nVP_LOG_KEEP=20\n' | sudo tee -a /etc/vp/broker.env >/dev/null && sudo systemctl restart vp-proxy vp" >/dev/null
for _ in $(seq 30); do on $a "curl -s -o /dev/null -u vp:$tok http://$bip:9094/v1/catalog" >/dev/null && break; sleep 1; done
catalogs() { on $broker "sudo sh -c 'cat /var/lib/vp/vp.log.[0-9]* /var/lib/vp/vp.log 2>/dev/null'" | grep -c '"event":"catalog"'; }
c0=$(catalogs)
on $a "for i in \$(seq 300); do curl -s -o /dev/null -u vp:$tok http://$bip:9094/v1/catalog; done" >/dev/null
on $a "cat >~/loop.py" <<'EOF' >/dev/null
import os, urllib.request
req = urllib.request.Request("https://httpbin.org/anything/loop", headers={"Authorization": "Bearer " + os.environ["API_TOKEN"]})
for _ in range(30):
    try: urllib.request.urlopen(req).read()
    except Exception as e: print(e)
EOF
on $a "timeout 120 vp run -- python3 loop.py" >/dev/null
sleep 1
check "logs: vp.log and audit.log both rotated under the services, no newer file past 8K" "audit yes vp yes | 0" \
  "$(on $broker "for l in audit vp; do printf '%s %s ' \$l \$(sudo test -f /var/lib/vp/\$l.log.2 && echo yes || echo no); done
    echo \"| \$(sudo sh -c 'cd /var/lib/vp && for l in audit vp; do n=\$(ls \$l.log.* | sort -t. -k3 -n | tail -1)
      find . -maxdepth 1 -name \"\$l.log*\" ! -name \$n -size +8k; done' | wc -l)\"")"
check "logs: rotated files are the vp user's, 0600" "600 vp" \
  "$(on $broker "sudo sh -c 'stat -c \"%a %U\" /var/lib/vp/vp.log* /var/lib/vp/audit.log*'" | sort -u | paste -sd' ')"
check "logs: every catalog call in vp.log, across its rotated files" "300" "$(($(catalogs) - c0))"
check "logs: vp audit finds every proxied request across the rotated files" "30" \
  "$(on $broker "vp audit --grant $p_script" | grep -c 'swapped	GET httpbin.org/anything/loop')"

boxd machine reboot $broker >/dev/null 2>&1 || on $broker "sudo systemctl reboot" >/dev/null
sleep 10
ip_of $broker >/dev/null
for _ in $(seq 30); do [[ "$(on $broker "systemctl is-active vp-proxy vp" | paste -sd' ')" == "active active" ]] && break; sleep 2; done
check "reboot: services active again" "active active" "$(on $broker "systemctl is-active vp-proxy vp" | paste -sd' ')"
for _ in $(seq 30); do [[ $(on $a "curl -s -m 3 -o /dev/null -w '%{http_code}' http://$bip:9094/") == 404 ]] && break; sleep 2; done
check "reboot: the script's swap still works" "Bearer <placeholder> swapped" "$(demo "$p_script")"
on $broker "vp revoke $p_script" >/dev/null
check "revoke: the script now fails loudly" "credential_revoked" \
  "$(on $a "VP_SCHEMA=/dev/null timeout 60 vp run -- curl -s -H 'Authorization: Bearer $p_script' https://httpbin.org/anything/demo" |
    python3 -c 'import json,sys;print(json.load(sys.stdin).get("error"))' 2>&1)"

check "machine: root finds no real value in env or on disk" "0" "$(on $a "{ sudo env; sudo timeout 600 grep -rsIF -e '$real_script' -e '$real_openai' -e '$real_anthropic' / \
  --exclude-dir=proc --exclude-dir=sys --exclude-dir=dev --exclude-dir=run; } | grep -cF -e '$real_script' -e '$real_openai' -e '$real_anthropic'")"

p_tok=$(ph mock-script --machine $a --var TOK_TOKEN --host httpbin.org --path "'/anything/*'")
proxied() {
  local m=tok-$(openssl rand -hex 4) r
  r=$(on "$1" "curl -s --cacert /etc/vp/ca.crt -x 'http://${2:+$2@}$bip:8080' -H 'Authorization: Bearer $3' https://httpbin.org/anything/$m" |
    sudo python3 -c 'import json,sys; d=json.load(sys.stdin); print(d.get("error") or d["headers"]["Authorization"].replace(sys.argv[1], "<placeholder>"))' "$3" 2>&1)
  [[ $r == Bearer* ]] && r="$r $(swapped_row "$3" $m)"
  echo "$r"
}
on $a "cat /etc/vp/ca.crt" >"$tmp/ca.crt" && boxd machine cp "$tmp/ca.crt" "$x:/tmp/ca.crt" >/dev/null 2>&1 && on $x "sudo install -d /etc/vp && sudo cp /tmp/ca.crt /etc/vp/ca.crt" >/dev/null
check "token: the machine's placeholder works with its token" "Bearer <placeholder> swapped" "$(proxied $a "vp:$tok" "$p_tok")"
check "token: stolen placeholder on the machine, without the token (skipping vp run)" "credential_no_client_credential" "$(proxied $a "" "$p_tok")"
check "token: stolen placeholder on the machine, with a made-up token" "credential_no_client_credential" "$(proxied $a "vp:vpm_0000" "$p_tok")"
check "token: placeholder and token copied to the stranger" "credential_wrong_machine" "$(proxied $x "vp:$tok" "$p_tok")"
has "token: the broker refuses the copied token from the stranger" "is not an address of machine $a" \
  "$(on $x "curl -sS -H 'Authorization: Bearer $tok' http://$bip:9094/v1/env")"
has "token: the stranger's installer fails with the copied token" "is not an address of machine $a" "$(on $x "$install_cmd; echo exit \$?")"
check "token: the proxy log never holds the token" "0" "$(on $broker "sudo sh -c 'cat /var/lib/vp/audit.log* /var/lib/vp/vp.log*'" | grep -cF "$tok")"
has "revoke: vp revoke --machine revokes the token" "token revoked" "$(on $broker "vp revoke --machine $a")"
has "revoke: vp run on the machine refuses to start" "token was revoked" "$(on $a "vp run -- true 2>&1")"
check "revoke: its placeholder fails loudly even with the token" "credential_revoked" "$(proxied $a "vp:$tok" "$p_tok")"
code=$(on $broker "vp machine token $a" | grep -m1 -oE 'vpe_[0-9a-f]+')
out=$(on $a "curl -sS -H 'Authorization: Bearer $code' http://$bip:9094/v1/install | sh")
has "re-enroll: the installer enrolls again" "vp is set up: this is machine $a" "$out"
tok2=$(on $a "cat ~/.config/vp/token")
check "re-enroll: a new token" "new" "$([[ ${tok2:0:4} == vpm_ && $tok2 != "$tok" ]] && echo new)"
has "re-enroll: the old token is refused" "401" "$(on $a "curl -s -w '%{http_code}' -H 'Authorization: Bearer $tok' http://$bip:9094/v1/env")"
p_tok=$(ph mock-script --machine $a --var TOK_TOKEN --host httpbin.org --path "'/anything/*'")
m=tok-$(openssl rand -hex 4)
check "re-enroll: a new grant works through vp run" "Bearer <placeholder> swapped" \
  "$(on $a "VP_SCHEMA=/dev/null timeout 60 vp run -- curl -s -H 'Authorization: Bearer $p_tok' https://httpbin.org/anything/$m" |
    python3 -c 'import json,sys; print(json.load(sys.stdin)["headers"]["Authorization"].replace(sys.argv[1], "<placeholder>"))' "$p_tok" 2>&1) $(swapped_row "$p_tok" $m)"
check "re-enroll: and not with the old token" "credential_no_client_credential" "$(proxied $a "vp:$tok" "$p_tok")"
on $broker "vp machine rm $a" >/dev/null
has "machine rm: the broker no longer knows the token" "not a registered machine" "$(on $a "vp run -- true 2>&1")"
check "machine rm: its placeholder is rejected, its grants revoked with it" "credential_revoked" "$(proxied $a "vp:$tok2" "$p_tok")"

[[ $fail == 0 ]] || { echo; echo "broker logs:"; on $broker "sudo tail -5 /var/lib/vp/vp.log; sudo tail -3 /var/lib/vp/audit.log"; echo "claude:"; tail -5 <<<"$claude"; echo "codex:"; tail -8 <<<"$codex"; }
exit $fail
