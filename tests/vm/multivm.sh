#!/usr/bin/env bash
set -uo pipefail
cd "$(dirname "$0")/.."
export PATH="$HOME/.local/bin:$PATH" BOXD_TOKEN="${BOXD_TOKEN:-${BOXD_API_KEY:-}}"
[[ -n "$BOXD_TOKEN" ]] || { echo "set BOXD_TOKEN or BOXD_API_KEY to a boxd API key" >&2; exit 1; }
command -v boxd >/dev/null || { echo "install the boxd CLI first" >&2; exit 1; }
tsk=${TS_AUTHKEY_FILE:-}
[[ -z "$tsk" || -s "$tsk" ]] || { echo "TS_AUTHKEY_FILE: $tsk is empty or missing" >&2; exit 1; }

sfx=${VP_VMS:-$(openssl rand -hex 3)}
broker=vp-broker-$sfx a=vp-machine-a-$sfx b=vp-machine-b-$sfx x=vp-stranger-$sfx
tmp=$(mktemp -d)
on() { local m=$1; shift; boxd machine exec "$m" -- bash -c "$*" 2>&1; }
leave_tailnet() {
  for m in $x $b $broker; do on $m "sudo tailscale logout" >/dev/null; done
  local left
  for _ in $(seq 15); do
    left=$(on $a "tailscale status --json" | python3 -c "import json,sys
p=json.load(sys.stdin).get('Peer') or {}
print(' '.join(n['HostName'] for n in p.values() if n['HostName'] in '$x $b $broker'.split()))")
    [[ -z "$left" ]] && break
    sleep 2
  done
  on $a "sudo tailscale logout" >/dev/null
  echo "tailnet: broker, machine-b and stranger left (still listed on machine-a: ${left:-none}); machine-a: $(on $a "tailscale status" | head -1)"
}
down() {
  rm -rf "$tmp"
  if [[ "${KEEP:-}" == 1 ]]; then echo "VMs kept: VP_VMS=$sfx ./vm/multivm.sh to reuse them"; return; fi
  [[ -n "$tsk" && -n "${tip:-}" ]] && leave_tailnet
  for m in $broker $a $b $x; do boxd machine rm "$m" -y >/dev/null 2>&1; done
}
trap down EXIT

echo "VMs: $broker $a $b $x"
source ./vm/boxd-vms.sh
vms_new --delete-after 3h $broker $a $b $x && wg_star $broker $a $b $x || exit 1
ip_of() { vm_ip "$1" || exit 1; }
bip=$(ip_of $broker) && aip=$(ip_of $a) && bbip=$(ip_of $b) && xip=$(ip_of $x) || exit 1
echo "WireGuard IPs: broker $bip, machine-a $aip, machine-b $bbip, stranger $xip"

hip=$bip na=machine-a nb=machine-b xsrc=$xip
ts_install() {
  on $1 "for _ in 1 2 3 4 5 6; do command -v tailscale >/dev/null && break
    k=\$(curl -fsSL --retry 5 https://pkgs.tailscale.com/stable/ubuntu/noble.noarmor.gpg | base64 -w0) && [ -n \"\$k\" ] &&
    echo \"\$k\" | base64 -d | sudo tee /usr/share/keyrings/tailscale-archive-keyring.gpg >/dev/null &&
    echo 'deb [signed-by=/usr/share/keyrings/tailscale-archive-keyring.gpg] https://pkgs.tailscale.com/stable/ubuntu noble main' |
      sudo tee /etc/apt/sources.list.d/tailscale.list >/dev/null &&
    sudo apt-get update -qq -o Dir::Etc::sourcelist=sources.list.d/tailscale.list -o Dir::Etc::sourceparts=- >/dev/null 2>&1 &&
    sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq tailscale >/dev/null 2>&1; sleep 2; done
    tailscale version | head -1" | tail -1
}
ts_keys=$([[ -n "$tsk" ]] && grep -c . "$tsk" || echo 0)
ts_key_for() {
  local k=$tmp/tskey-$2
  (umask 077; if ((ts_keys > 1)); then grep . "$tsk" | sed -n "${2}p"; else cat "$tsk"; fi >"$k")
  [[ -s $k ]] || { echo "TS_AUTHKEY_FILE has no key on line $2 for $1" >&2; return 1; }
  echo "$k"
}
ts_join() {
  local k
  k=$(ts_key_for $1 $2) || return 1
  on $1 "umask 077; : >~/.tskey" >/dev/null
  boxd machine cp "$k" "$1:/home/boxd/.tskey" >/dev/null 2>&1 || { rm -f "$k"; echo "could not copy the auth key to $1" >&2; return 1; }
  rm -f "$k"
  on $1 "chmod 600 ~/.tskey; sudo tailscale up --auth-key=file:\$HOME/.tskey --hostname=$1 --accept-dns=false >/tmp/ts-up.log 2>&1;
    rc=\$?; shred -u ~/.tskey 2>/dev/null || rm -f ~/.tskey; [ \$rc = 0 ] && tailscale ip -4 || cat /tmp/ts-up.log" | tail -1
}
if [[ -n "$tsk" ]]; then
  for m in $broker $a $b $x; do echo "$m: tailscale $(ts_install $m)" & done; wait
  tip=$(ts_join $broker 1) && tai=$(ts_join $a 2) && tbi=$(ts_join $b 3) || exit 1
  for v in "$tip" "$tai" "$tbi"; do [[ $v =~ ^100\. ]] || { echo "tailscale up failed: $v"; exit 1; }; done
  echo "tailnet IPs: broker $tip, machine-a $tai, machine-b $tbi"
  hip=$tip na=$a nb=$b
fi

(cd .. && git ls-files -co --exclude-standard -z | tar --null -T - -czf "$tmp/repo.tgz")
size=$(wc -c <"$tmp/repo.tgz")
for _ in 1 2 3 4; do
  boxd machine cp "$tmp/repo.tgz" "$broker:/tmp/repo.tgz" >/dev/null 2>&1
  [[ "$(on $broker "wc -c </tmp/repo.tgz" | tail -1)" == "$size" ]] && break
done
[[ "$(on $broker "wc -c </tmp/repo.tgz" | tail -1)" == "$size" ]] || { echo "could not copy the repository to $broker"; exit 1; }
on $broker "mkdir -p ~/vp && tar -xzf /tmp/repo.tgz -C ~/vp && for i in 1 2 3; do
  { [ -x ~/.cargo/bin/cargo ] || curl -sSf --retry 5 https://sh.rustup.rs | sh -s -- -y -q --profile minimal >/dev/null; } &&
  ~/vp/tests/setup.sh >/tmp/setup.log 2>&1 && break; echo \"setup.sh failed (try \$i): \$(tail -1 /tmp/setup.log)\"; done; tail -1 /tmp/setup.log"
on $broker "pkill -x iron-proxy; pkill -x vp; sleep 0.5; cd ~/vp/tests &&
  printf 'sk-ant-MOCK-%s' \$(openssl rand -hex 8) >.state/vault/mock-anthropic-key-$sfx &&
  IRON_PROXY_TUNNEL_LISTEN=$hip:8080 VP_RUN_LISTEN=$hip:9094 ${tsk:+VP_UI_LISTEN=$hip:9095} \
  setsid nohup ./start.sh >/tmp/broker.log 2>&1 </dev/null &
  for _ in \$(seq 40); do grep -q 'tunnel proxy starting' /tmp/broker.log && break; sleep 0.5; done" >/dev/null
on $broker "grep -q 'tunnel proxy starting' /tmp/broker.log" >/dev/null || { echo "the broker did not start:"; on $broker "tail /tmp/broker.log"; exit 1; }

vp() { on $broker "cd ~/vp/tests && ../target/release/vp $*"; }
if [[ -n "$tsk" ]]; then
  peers=$(on $broker "tailscale status --json" | python3 -c "import json,sys
d=json.load(sys.stdin)
print('tagged' if 'tag:agent' in (d['Self'].get('Tags') or []) else 'untagged',
      *[n['HostName'] for n in (d.get('Peer') or {}).values() if n['HostName'] in ('$a', '$b')])")
  if [[ "$peers" != *"$a"*"$b"* && "$peers" != *"$b"*"$a"* ]]; then
    echo "the broker does not see both machines on the tailnet ($peers): the tailnet policy gives tag:agent no access."
    echo 'Add to the policy file: {"src": ["tag:agent"], "dst": ["tag:agent"], "ip": ["tcp:8080", "tcp:9094", "tcp:9095"]} under "grants"'
    exit 1
  fi
  if [[ $peers == tagged* ]]; then
    echo "machines are tagged tag:agent: vp machine import"; sel=""
  else
    echo "machines are untagged (the auth key has no tag): vp machine import --tag '' --name ..."; sel="--tag '' --name $a --name $b"
  fi
  on $broker "cd ~/vp/tests && tailscale status --json | ../target/release/vp machine import --yes $sel -" | sed 's/^/  /'
  name_of() { vp machine list | awk -F'\t' -v ip="$1" '{n=split($2,a,","); for(i=1;i<=n;i++) if(a[i]==ip) print $1}'; }
  na=$(name_of $tai) nb=$(name_of $tbi)
  [[ -n "$na" && -n "$nb" ]] || { echo "vp machine import did not register both machines"; vp machine list; exit 1; }
  echo "registered: machine-a as $na, machine-b as $nb"
  echo "tailscale whois $tai (machine-a), as the broker sees it:"
  on $broker "tailscale whois --json $tai" | python3 -c 'import json,sys
w=json.load(sys.stdin); n=w.get("Node",{}); u=w.get("UserProfile",{})
print("  node", n.get("Name"), "| tags", n.get("Tags"), "| user", u.get("LoginName"), "/", u.get("DisplayName"), "| caps", sorted((w.get("CapMap") or {}).keys()))' 2>&1
else
  vp machine add machine-a "$aip" >/dev/null
  vp machine add machine-b "$bbip" >/dev/null
fi
vp secret add mock-anthropic-key-$sfx "file:.state/vault/mock-anthropic-key-$sfx" >/dev/null
grant() { vp grant "$@" "2>/dev/null" | grep -m1 '^[A-Z_]*=ph_' | cut -d= -f2; }
a_openai=$(grant mock-openai-key --machine $na --var OPENAI_API_KEY --host httpbin.org --path "'/anything/openai/*'")
a_github=$(grant mock-github-token --machine $na --var GITHUB_TOKEN --host httpbin.org --method GET --path "'/anything/github/*'")
vp grant mock-webhook-secret --machine $na --var WEBHOOK_SECRET --mode passthrough >/dev/null
b_anthropic=$(grant mock-anthropic-key-$sfx --machine $nb --var ANTHROPIC_API_KEY --host httpbin.org --path "'/anything/anthropic/*'" --header x-api-key)
a_anthropic=$(grant mock-anthropic-key-$sfx --machine $na --var ANTHROPIC_API_KEY --host httpbin.org --path "'/anything/anthropic/*'" --header x-api-key)
b_openai=$(grant mock-openai-key --machine $nb --var OPENAI_API_KEY --host httpbin.org --path "'/anything/openai/*'")
b_github=$(grant mock-github-token --machine $nb --var GITHUB_TOKEN --host httpbin.org --method GET --path "'/anything/github/*'")

boxd machine cp "$broker:/home/boxd/vp/target/release/vp" "$tmp/vp" >/dev/null 2>&1 &&
  boxd machine cp "$broker:/home/boxd/vp/tests/.state/ca/ca.crt" "$tmp/ca.crt" >/dev/null 2>&1 || exit 1
{ cat vp.schema; echo "ANTHROPIC_API_KEY      proxy"; } >"$tmp/vp.schema"
for m in $a $b $x; do
  on $m "rm -rf ~/vp && mkdir -p ~/vp" >/dev/null
  for f in vp ca.crt; do boxd machine cp "$tmp/$f" "$m:/home/boxd/vp/$f" >/dev/null 2>&1; done
  on $m "chmod +x ~/vp/vp" >/dev/null
done
boxd machine cp "$tmp/vp.schema" "$a:/home/boxd/vp/vp.schema" >/dev/null 2>&1
machine_env="export VP_PROXY=http://$hip:8080 VP_BROKER=http://$hip:9094 VP_CA=\$HOME/vp/ca.crt; cd ~/vp"
for pair in "$a $na" "$b $nb"; do
  read -r m name <<<"$pair"
  code=$(vp machine token "$name" | grep -m1 -oE 'vpe_[0-9a-f]+')
  on $m "$machine_env; ./vp enroll $code" | sed 's/^/  /'
done

real_openai=$(on $broker "cat ~/vp/tests/.state/vault/mock-openai-key")
real_github=$(on $broker "cat ~/vp/tests/.state/vault/mock-github-token")
real_webhook=$(on $broker "cat ~/vp/tests/.state/vault/mock-webhook-secret")
real_anthropic=$(on $broker "cat ~/vp/tests/.state/vault/mock-anthropic-key-$sfx")
fail=0
check() {
  if [[ "$3" == "$2" ]]; then echo "PASS  $1"; else echo "FAIL  $1: expected '$2', got '$3'"; fail=1; fi
}
run_a() { on $a "$machine_env; timeout 60 $1"; }
run_on() { on "$1" "$machine_env; timeout 60 $2"; }
auth_of='python3 -c "import json,sys;print((lambda s:__import__(\"base64\").b64decode(__import__(\"base64\").b64decode(s)))(json.load(sys.stdin)[\"received\"][\"Authorization\"]).decode())"'
error_of='python3 -c "import json,sys;print(json.load(sys.stdin)[\"error\"])"'
post() { echo "env VP_SCHEMA=/dev/null ./vp run -- curl -s -X POST -H 'Authorization: Bearer $1' https://httpbin.org/anything/openai/v1/chat"; }
fetch_js='fetch("https://httpbin.org/anything/github/x",{headers:{Authorization:"Bearer "+process.env.GITHUB_TOKEN}}).then(r=>r.json()).then(j=>console.log(Buffer.from(Buffer.from(j.received.Authorization,"base64").toString(),"base64").toString()))'
py='import urllib.request,json,os;r=urllib.request.Request("https://httpbin.org/anything/github/x",headers={"Authorization":"Bearer "+os.environ["GITHUB_TOKEN"]});print((lambda s:__import__("base64").b64decode(__import__("base64").b64decode(s)))(json.load(urllib.request.urlopen(r))["received"]["Authorization"]).decode())'
tcp() { on "$1" "timeout 5 bash -c 'exec 3<>/dev/tcp/$2/$3' 2>/dev/null && echo open || echo blocked" | tail -1; }

echo
if [[ -n "$tsk" ]]; then
  for port in 8080 9093 9094 9095; do
    check "off-tailnet stranger: broker private IP port $port closed" "blocked" "$(tcp $x $bip $port)"
    check "off-tailnet stranger: broker tailnet IP port $port unreachable" "blocked" "$(tcp $x $hip $port)"
  done
  check "private IP: machine-a can't use the proxy on the broker's private IP either" "blocked" "$(tcp $a $bip 8080)"
  drops() { on $broker "sudo iptables -L ts-input -v -n -x" | awk '$3 == "DROP" && $6 == "!tailscale0" && $8 == "100.64.0.0/10" {print $1; exit}'; }
  seen() { on $broker "cat ~/vp/tests/.state/vp.log.[0-9]* ~/vp/tests/.state/vp.log 2>/dev/null | grep -c '$tai'" | tail -1; }
  s0=$(seen)
  d0=$(drops)
  wgpeer=$(on $x "sudo wg show wg0 peers" | head -1)
  on $x "sudo ip addr add $tai/32 dev wg0 && sudo wg set wg0 peer $wgpeer allowed-ips 10.78.0.1/32,$tip/32 && sudo ip route add $tip/32 dev wg0" >/dev/null
  check "spoof over WireGuard: machine-a's 100.x from the stranger gets no vp run answer" "000" \
    "$(on $x "curl -s -o /dev/null -w '%{http_code}' -m 8 --interface $tai http://$tip:9094/v1/env" | tail -1)"
  check "spoof over WireGuard: no proxy answer either" "000" \
    "$(on $x "curl -s -o /dev/null -w '%{http_code}' -m 8 --interface $tai -x http://$tip:8080 https://httpbin.org/get" | tail -1)"
  on $x "sudo ip route del $tip/32; sudo wg set wg0 peer $wgpeer allowed-ips 10.78.0.1/32; sudo ip addr del $tai/32 dev wg0" >/dev/null
  echo "      (broker ts-input drops: $d0 -> $(drops); unchanged means the broker's WireGuard dropped the spoof first)"
  read -r ctl sp spx d0 d1 < <(on $broker "drops() { sudo iptables -L ts-input -v -n -x | awk '\$3 == \"DROP\" && \$6 == \"!tailscale0\" && \$8 == \"100.64.0.0/10\" {print \$1; exit}'; }
    sudo ip netns add vpspoof && sudo ip link add vpspoof0 type veth peer name vpspoof1 &&
    sudo ip link set vpspoof1 netns vpspoof && sudo ip addr add 192.168.250.1/30 dev vpspoof0 && sudo ip link set vpspoof0 up &&
    sudo ip netns exec vpspoof sh -c 'ip addr add 192.168.250.2/30 dev vpspoof1; ip addr add $tai/32 dev vpspoof1;
      ip link set vpspoof1 up; ip route add $tip/32 via 192.168.250.1' >/dev/null 2>&1
    c() { sudo ip netns exec vpspoof curl -s -o /dev/null -w '%{http_code}' -m 5 \"\$@\"; }
    ctl=\$(c --interface 192.168.250.2 http://$tip:9094/v1/env); d0=\$(drops)
    sp=\$(c --interface $tai http://$tip:9094/v1/env); spx=\$(c --interface $tai -x http://$tip:8080 https://httpbin.org/get)
    echo \$ctl \$sp \$spx \$d0 \$(drops); sudo ip netns del vpspoof" | tail -1)
  check "spoof on a LAN interface: control with an honest source reaches vp serve" "403" "$ctl"
  check "spoof on a LAN interface: machine-a's 100.x gets no vp run answer" "000" "$sp"
  check "spoof on a LAN interface: no proxy answer either" "000" "$spx"
  check "spoof on a LAN interface: the broker's ts-input rule dropped it" "yes" "$([[ ${d1:-0} -gt ${d0:-0} ]] && echo yes || echo no)"
  echo "      (broker ts-input drops: $d0 -> $d1)"
  check "spoof: vp serve logged nothing new from machine-a's address" "$s0" "$(seen)"
  txi=$(ts_join $x 4)
  [[ $txi =~ ^100\. ]] || { echo "stranger: tailscale up failed: $txi"; exit 1; }
  echo "stranger joined the tailnet as $txi, unregistered"
  xsrc=$txi
  check "tailnet stranger: broker sees it in tailscale status but not as a machine" "seen unregistered" \
    "$(on $broker "tailscale status | grep -q $txi && echo seen") $(name_of $txi | grep -q . && echo registered || echo unregistered)"
  check "tailnet stranger: owner page API without the token" "401" \
    "$(on $x "curl -s -o /dev/null -w '%{http_code}' -m 10 http://$hip:9095/api/state")"
  check "tailnet: owner page refuses machine-a even before the token" "403" \
    "$(on $a "curl -s -o /dev/null -w '%{http_code}' -m 10 http://$hip:9095/")"
  echo "tailscale whois $txi (stranger), as the broker sees it:"
  on $broker "tailscale whois --json $txi" | python3 -c 'import json,sys
w=json.load(sys.stdin); n=w.get("Node",{}); u=w.get("UserProfile",{})
print("  node", n.get("Name"), "| tags", n.get("Tags"), "| user", u.get("LoginName"))' 2>&1
fi
check "machine-a: placeholder swapped (curl)" "Bearer $real_openai" \
  "$(run_a "./vp run -- bash -c 'curl -s -X POST -H \"Authorization: Bearer \$OPENAI_API_KEY\" https://httpbin.org/anything/openai/v1/chat' | $auth_of")"
check "machine-a: placeholder swapped (Node fetch)" "Bearer $real_github" "$(run_a "./vp run -- node -e '$fetch_js'")"
check "machine-a: placeholder swapped (Python)" "Bearer $real_github" "$(run_a "./vp run -- python3 -c '$py'")"
check "machine-b: its own placeholder swapped (curl)" "Bearer $real_openai" "$(run_on $b "$(post "$b_openai") | $auth_of")"
check "machine-b: its own placeholder swapped (Python, no schema)" "Bearer $real_github" "$(run_on $b "./vp run -- python3 -c '$py'")"
check "machine-a: vp run gives this machine's placeholder" "$a_openai" "$(run_a "./vp run -- printenv OPENAI_API_KEY")"
check "machine-b: vp run gives this machine's placeholder" "$b_openai" "$(run_on $b "./vp run -- printenv OPENAI_API_KEY")"
check "binding: machine-a's placeholder copied to machine-b is rejected" "credential_wrong_machine" "$(run_on $b "$(post "$a_openai") | $error_of")"
check "binding: machine-b's placeholder copied to machine-a is rejected" "credential_wrong_machine" "$(run_a "$(post "$b_openai") | $error_of")"
check "binding: machine-a's placeholder from the unregistered stranger is rejected" "credential_wrong_machine" \
  "$(on $x "timeout 30 curl -s --cacert ~/vp/ca.crt -x http://$hip:8080 -X POST -H 'Authorization: Bearer $a_openai' https://httpbin.org/anything/openai/v1/chat | $error_of")"
check "passthrough: the real value reaches only vp run's child on machine-a" "$real_webhook" "$(run_a "./vp run -- printenv WEBHOOK_SECRET")"
check "passthrough: machine-b has no passthrough grant" "" "$(run_on $b "./vp run -- printenv WEBHOOK_SECRET")"
check "schema: withheld and omit on machine-a" "ph_withheld unset" \
  "$(run_a "env AWS_SECRET_ACCESS_KEY=x ./vp run -- bash -c 'echo \${STRIPE_SECRET_KEY%%_[0-9a-f]*} \${AWS_SECRET_ACCESS_KEY:-unset}'")"

run_a "./vp run -- env ANTHROPIC_BASE_URL=https://httpbin.org/anything/anthropic CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1 \
  claude -p 'say hi' --max-turns 1" >"$tmp/claude.out"
run_on $b "./vp run -- codex exec --skip-git-repo-check -c model_provider=vpmock \
  -c 'model_providers.vpmock={name=\"vpmock\",base_url=\"https://httpbin.org/anything/openai/v1\",env_key=\"OPENAI_API_KEY\",wire_api=\"responses\"}' 'say hi'" >"$tmp/codex.out"

check "machine-b: its Anthropic placeholder swapped (x-api-key, second grant on the header)" "swapped" \
  "$(run_on $b "./vp run -- curl -s -X POST -H 'x-api-key: $b_anthropic' https://httpbin.org/anything/anthropic/v1/messages" |
    python3 -c 'import json,sys;print("placeholder" if "ph_" in (lambda s:__import__("base64").b64decode(__import__("base64").b64decode(s)))(json.load(sys.stdin)["received"].get("X-Api-Key","")).decode() else "swapped")' 2>&1)"
check "catalog: machine-a sees its own grant status" "granted as OPENAI_API_KEY" \
  "$(run_a "./vp run -- bash -c 'curl -s \"\$VP_CATALOG\"'" | awk -F'\t' '$1 == "mock-openai-key" {print $2}')"
check "catalog: refused for the unregistered VM" "403" "$(on $x "curl -s -o /dev/null -w '%{http_code}' -m 10 http://$hip:9094/v1/catalog")"
check "vp run: refused on the unregistered VM" "refused" \
  "$(run_on $x "./vp run -- true >/dev/null 2>&1 && echo started || echo refused")"
check "vp run endpoint: 403 for the unregistered VM" "403" "$(on $x "curl -s -o /dev/null -w '%{http_code}' -m 10 http://$hip:9094/v1/env")"
for m in $a $b $x; do
  check "broker: management API (9092) not reachable from ${m%-$sfx}" "blocked" "$(tcp $m $hip 9092)"
  check "broker: metrics (9090) not reachable from ${m%-$sfx}" "blocked" "$(tcp $m $hip 9090)"
done
check "broker: management API answers on its own loopback" "200" \
  "$(on $broker "curl -s -o /dev/null -w '%{http_code}' -X POST -H \"Authorization: Bearer \$(cat ~/vp/tests/.state/mgmt-token)\" http://127.0.0.1:9092/v1/reload")"
pub=$(boxd machine get $broker --json | python3 -c 'import json,sys;print(json.load(sys.stdin)["public_ip"])')
for to in "$pub:8080" "$broker.nyc.boxd.sh:443"; do
  check "internet: no proxying through $to" "000" \
    "$(curl -s -o /dev/null -w '%{http_code}' -m 10 -x "http://$to" https://httpbin.org/get)"
done
for port in 9092 9093 9094; do
  check "internet: broker public IP port $port does not answer HTTP" "000" \
    "$(curl -s -o /dev/null -w '%{http_code}' -m 10 "http://$pub:$port/v1/catalog")"
done

vp revoke "$a_openai" >/dev/null
check "revoke: machine-a's revoked placeholder fails loudly" "credential_revoked" "$(run_a "$(post "$a_openai") | $error_of")"
check "revoke: vp run refuses to start when the schema's grant is gone" "refused" \
  "$(run_a "./vp run -- true >/dev/null 2>&1 && echo started || echo refused")"
check "revoke: machine-b's grant for the same secret still works" "Bearer $real_openai" "$(run_on $b "$(post "$b_openai") | $auth_of")"
a_short=$(grant mock-openai-key --machine $na --var SHORT_KEY --host httpbin.org --path "'/anything/openai/*'" --ttl 15s)
short_start=$(date +%s)
check "expiry: short grant works before its TTL" "Bearer $real_openai" "$(run_a "$(post "$a_short") | $auth_of")"
left=$((short_start + 18 - $(date +%s))); ((left > 0)) && sleep $left
check "expiry: the same placeholder fails loudly after its TTL" "credential_expired" "$(run_a "$(post "$a_short") | $error_of")"

for m in $a $b $x; do
  check "${m%-$sfx}: root finds no real value in env or on disk" "0" "$(on $m "{ sudo env; sudo timeout 600 grep -rsIF -e '$real_openai' -e '$real_github' -e '$real_webhook' -e '$real_anthropic' / \
    --exclude-dir=proc --exclude-dir=sys --exclude-dir=dev --exclude-dir=run; } | grep -cF -e '$real_openai' -e '$real_github' -e '$real_webhook' -e '$real_anthropic'")"
done

audit() { vp audit --grant "$1" | awk -F'\t' -v ev="$2" -v path="${3:-/}" '$4 == ev && index($5, path) {print $3}' | sort | uniq -c | awk '{print $2 "x" $1}' | paste -sd' '; }
check "audit: machine-a's OpenAI grant" "${na}x1" "$(audit "$a_openai" swapped)"
check "audit: machine-a's GitHub grant (Node, Python)" "${na}x2" "$(audit "$a_github" swapped)"
check "audit: machine-b's OpenAI grant" "${nb}x2" "$(audit "$b_openai" swapped /v1/chat)"
check "audit: machine-a's placeholder copied to machine-b, and from the stranger" "$xsrc""x1 ${nb}x1" "$(audit "$a_openai" rejected:wrong_machine)"
check "audit: machine-b's placeholder copied to machine-a" "${na}x1" "$(audit "$b_openai" rejected:wrong_machine)"
check "audit: revoked placeholder rejected on machine-a" "${na}x1" "$(audit "$a_openai" rejected:revoked)"
check "audit: expired placeholder rejected on machine-a" "${na}x1" "$(audit "$a_short" rejected:expired)"
check "audit: Codex's Authorization swapped on machine-b" "yes" "$([[ "$(audit "$b_openai" swapped /v1/responses)" == "$nb"x* ]] && echo yes || echo no)"
check "audit: Claude Code's x-api-key swapped on machine-a" "yes" "$([[ "$(audit "$a_anthropic" swapped)" == "$na"x* ]] && echo yes || echo no)"

if ((ts_keys >= 5)); then
  echo
  echo "owner page over tailscale serve: the stranger rejoins with the owner's untagged key"
  on $x "sudo tailscale logout" >/dev/null
  txo=$(ts_join $x 5)
  [[ $txo =~ ^100\. ]] || { echo "owner device: tailscale up failed: $txo"; exit 1; }
  owner=$(on $x "tailscale status --json" | python3 -c 'import json,sys
d=json.load(sys.stdin); print((d.get("User") or {}).get(str(d["Self"].get("UserID")), {}).get("LoginName", ""))')
  dns=$(on $broker "tailscale status --json" | python3 -c 'import json,sys;print(json.load(sys.stdin)["Self"]["DNSName"].rstrip("."))')
  echo "owner device $txo signed in as ${owner:-nobody}; broker $dns"
  on $broker "pkill -x iron-proxy; pkill -x vp; sleep 0.5; cd ~/vp/tests &&
    IRON_PROXY_TUNNEL_LISTEN=$hip:8080 VP_RUN_LISTEN=$hip:9094 VP_UI_LISTEN=127.0.0.1:9095 VP_OWNER='$owner' VP_TAILSCALE=tailscale \
    setsid nohup ./start.sh >/tmp/broker-owner.log 2>&1 </dev/null &
    for _ in \$(seq 40); do grep -q 'tunnel proxy starting' /tmp/broker-owner.log && break; sleep 0.5; done
    timeout 300 sudo tailscale serve --bg --yes --https=443 http://127.0.0.1:9095" | tail -1
  owner_page() { on "$1" "curl -s -m 60 --resolve $dns:443:$hip https://$dns/api/state" | python3 -c 'import json,sys
try: o=json.load(sys.stdin)["owner"]; print(o.get("via"), o.get("login"))
except Exception: print("no-answer")'; }
  check "owner page: the owner's own device signs in through tailscale serve, no token" "tailnet $owner" "$(owner_page $x)"
  check "owner page: machine-a gets no session through tailscale serve" "refused" "$([[ $(owner_page $a) == tailnet* ]] && echo signed-in || echo refused)"
  check "owner page: not on the broker's tailnet IP any more, only loopback" "blocked" "$(tcp $x $hip 9095)"
  check "after the restart: machine-b's grant still swaps" "Bearer $real_openai" "$(run_on $b "$(post "$b_openai") | $auth_of")"
  check "after the restart: machine-a's revoked placeholder still fails" "credential_revoked" "$(run_a "$(post "$a_openai") | $error_of")"
fi

echo
echo "Broker audit for machine-a and machine-b (this run's grants):"
{ vp audit --grant "$a_openai" | head -1; for p in $a_openai $b_openai $a_short $a_anthropic $b_anthropic; do vp audit --grant "$p" | tail -n +2; done | sort -u; } | column -t -s $'\t'
[[ $fail == 0 ]] || { echo; echo "broker log tail:"; on $broker "tail -20 /tmp/broker.log"; echo "claude output:"; head -5 "$tmp/claude.out"; echo "codex output:"; tail -5 "$tmp/codex.out"; }
exit $fail
