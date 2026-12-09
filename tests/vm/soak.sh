#!/usr/bin/env bash
set -uo pipefail
cd "$(dirname "$0")/.."
export PATH="$HOME/.local/bin:$PATH" BOXD_TOKEN="${BOXD_TOKEN:-${BOXD_API_KEY:-}}"
[[ -n "$BOXD_TOKEN" ]] || { echo "set BOXD_TOKEN or BOXD_API_KEY to a boxd API key" >&2; exit 1; }
command -v boxd >/dev/null || { echo "install the boxd CLI first" >&2; exit 1; }
n=${MACHINES:-${AGENTS:-8}} minutes=${MINUTES:-60} interval=${SOAK_INTERVAL:-2} every=${CHURN_EVERY:-20}

sfx=$(openssl rand -hex 3)
broker=vp-soak-broker-$sfx
machines=()
for i in $(seq "$n"); do machines+=("vp-soak-$i-$sfx"); done
out=soak/runs/$sfx
mkdir -p "$out/results"
tmp=$(mktemp -d)
down() {
  rm -rf "$tmp"
  if [[ "${KEEP:-}" == 1 ]]; then echo "VMs kept: $broker ${machines[*]}"; return; fi
  for m in $broker "${machines[@]}"; do boxd machine rm "$m" -y >/dev/null 2>&1 & done
  wait
  echo "VMs deleted"
}
trap down EXIT
on() { local m=$1; shift; boxd machine exec "$m" -- bash -c "$*" 2>&1; }

echo "VMs: $broker ${machines[*]}; $minutes min; records in tests/$out"
source ./vm/boxd-vms.sh
vms_new --vcpu 4 --delete-after "$((minutes + 90))m" "$broker" &
vms_new --delete-after "$((minutes + 90))m" "${machines[@]}" &
wait
wg_star "$broker" "${machines[@]}" || exit 1
ip_of() { vm_ip "$1"; }
bip=$(ip_of "$broker") || exit 1
declare -A ip
for m in "${machines[@]}"; do ip[$m]=$(ip_of "$m") || exit 1; done
echo "broker $bip; machines ${ip[*]}"

(cd .. && git ls-files -co --exclude-standard -z | tar --null -T - -czf "$tmp/repo.tgz")
boxd machine cp "$tmp/repo.tgz" "$broker:/tmp/repo.tgz" >/dev/null 2>&1 || exit 1
on "$broker" "mkdir -p ~/vp && tar -xzf /tmp/repo.tgz -C ~/vp && for try in 1 2 3; do
  { ~/.cargo/bin/cargo --version >/dev/null 2>&1 || curl -sSf https://sh.rustup.rs | sh -s -- -y -q --profile minimal >/dev/null; } &&
  ~/vp/tests/setup.sh && exit 0; sleep 10; done; exit 1" | tail -1
on "$broker" "test -x ~/vp/target/release/vp" >/dev/null || { echo "broker setup failed"; exit 1; }
on "$broker" "set -e; mkdir -p ~/soak && cd ~/soak && cp ~/vp/tests/soak/*.* .
  openssl req -x509 -newkey rsa:2048 -nodes -keyout ca.key -out ca.crt -subj /CN=soak-upstream-ca -days 2 \
    -addext basicConstraints=critical,CA:TRUE -addext keyUsage=critical,keyCertSign 2>/dev/null
  openssl req -newkey rsa:2048 -nodes -keyout echo.key -out echo.csr -subj /CN=echo.soak.test 2>/dev/null
  printf 'subjectAltName=DNS:echo.soak.test' >ext
  openssl x509 -req -in echo.csr -CA ca.crt -CAkey ca.key -CAcreateserial -out echo.crt -days 2 -extfile ext 2>/dev/null
  sudo cp ca.crt /usr/local/share/ca-certificates/soak-upstream.crt && sudo update-ca-certificates >/dev/null 2>&1
  echo '$bip echo.soak.test' | sudo tee -a /etc/hosts >/dev/null
  sudo sysctl -qw net.ipv4.ip_unprivileged_port_start=0
  cd ~/vp/tests && for s in 1 2 3 4 5 6; do printf 'soak-MOCK-s%s-%s' \$s \$(openssl rand -hex 8) >.state/vault/soak-s\$s; done" >/dev/null || exit 1
on "$broker" "cd ~/soak && setsid nohup python3 echo.py $bip ~/vp/tests/.state/vault echo.crt echo.key echo.log >echo.err 2>&1 </dev/null &
  mkdir -p ~/soak/extra && cd ~/soak/extra && setsid nohup python3 -m http.server -b $bip 9096 >/dev/null 2>&1 </dev/null &
  cd ~/vp/tests && VP_LOG_MAX=${VP_LOG_MAX:-64M} VP_LOG_KEEP=${VP_LOG_KEEP:-10} VP_RETAIN=5m IRON_PROXY_TUNNEL_LISTEN=$bip:8080 VP_RUN_LISTEN=$bip:9094 \
  setsid nohup ./start.sh >/tmp/broker.log 2>&1 </dev/null &
  for _ in \$(seq 40); do grep -q 'tunnel proxy starting' /tmp/broker.log && break; sleep 0.5; done" >/dev/null
on "$broker" "grep -q 'tunnel proxy starting' /tmp/broker.log" >/dev/null || { echo "the broker did not start:"; on "$broker" "tail /tmp/broker.log"; exit 1; }
vp() { on "$broker" "cd ~/vp/tests && VP_RETAIN=5m ../target/release/vp $*"; }
for s in 1 2 3 4 5 6; do vp secret add soak-s$s file:.state/vault/soak-s$s >/dev/null; done
names=()
for i in $(seq "$n"); do vp machine add "soak-$i" "${ip[${machines[i - 1]}]}" >/dev/null; names+=("soak-$i"); done

boxd machine cp "$broker:/home/boxd/vp/target/release/vp" "$tmp/vp" >/dev/null 2>&1 &&
  boxd machine cp "$broker:/home/boxd/vp/tests/.state/ca/ca.crt" "$tmp/ca.crt" >/dev/null 2>&1 || exit 1
for m in "${machines[@]}"; do
  (
    on "$m" "rm -rf ~/vp ~/soak && mkdir -p ~/vp ~/soak" >/dev/null
    for f in "$tmp/vp" "$tmp/ca.crt"; do boxd machine cp "$f" "$m:/home/boxd/vp/" >/dev/null 2>&1; done
    for f in client.sh client.js client.py agent.sh; do boxd machine cp "soak/$f" "$m:/home/boxd/soak/$f" >/dev/null 2>&1; done
    on "$m" "chmod +x ~/vp/vp" >/dev/null
  ) &
done
wait
for i in $(seq "$n"); do
  code=$(vp machine token "soak-$i" | grep -m1 -oE 'vpe_[0-9a-f]+')
  on "${machines[i - 1]}" "VP_BROKER=http://$bip:9094 ~/vp/vp enroll $code" >/dev/null || { echo "soak-$i did not enroll"; exit 1; }
done

secs=$((minutes * 60))
on "$broker" "cd ~/vp/tests && VP_RETAIN=5m setsid nohup python3 ~/soak/churn.py $secs $every ${names[*]} >~/soak/churn.out 2>&1 </dev/null &
  INTERVAL=30 setsid nohup bash ~/soak/sample.sh >~/soak/samples.tsv 2>/dev/null </dev/null &" >/dev/null
sleep 5
for i in $(seq "$n"); do
  m=${machines[i - 1]}
  on "$m" "export VP_PROXY=http://$bip:8080 VP_BROKER=http://$bip:9094 VP_CA=\$HOME/vp/ca.crt SOAK_INTERVAL=$interval
    setsid nohup bash ~/soak/agent.sh $secs http://$bip:9096/soak-$i.env >/dev/null 2>&1 </dev/null &" >/dev/null
done
start=$(date +%s)
while (($(date +%s) < start + secs)); do
  left=$((start + secs - $(date +%s)))
  sleep $((left < 300 ? (left > 0 ? left : 1) : 300))
  echo "$(( ($(date +%s) - start) / 60 )) min: $(vp list | grep -cE '\s(never|in [0-9])') active grants, broker: $(on "$broker" "tail -1 ~/soak/samples.tsv | cut -f2,3,17,18" | tail -1) (proxy rss_kb fds, audit.log, vp.log bytes)"
done
for _ in $(seq 24); do
  busy=0
  for m in "${machines[@]}"; do [[ $(on "$m" "pgrep -fc [s]oak/agent.sh") == 0 ]] || busy=1; done
  ((busy == 0)) && break
  sleep 5
done
sleep 35

on "$broker" "pkill -f [s]oak/sample.sh; pkill -f [s]oak/churn.py; cd ~/vp/tests &&
  ../target/release/vp audit >~/soak/audit.tsv 2>/dev/null; cp .state/events.tsv ~/soak/
  cat .state/audit.log.[0-9]* .state/audit.log >~/soak/proxy.log 2>/dev/null
  grep -v -e '\"level\":\"INFO\"' -e '\"msg\":\"request\"' -e '^\$' ~/soak/proxy.log >~/soak/proxy-errors.txt
  cat .state/vp.log.[0-9]* .state/vp.log 2>/dev/null | grep -E 'retrying|rejected|failed|panic' >~/soak/serve-errors.txt
  grep -c 'pipeline reloaded' ~/soak/proxy.log >~/soak/reloads.txt; rm ~/soak/proxy.log
  cd ~/soak && tar -czf /tmp/soak.tgz echo.log ledger.tsv events.tsv churn.tsv churn.err audit.tsv samples.tsv proxy-errors.txt serve-errors.txt reloads.txt echo.err" >/dev/null
boxd machine cp "$broker:/tmp/soak.tgz" "$tmp/soak.tgz" >/dev/null 2>&1 && tar -xzf "$tmp/soak.tgz" -C "$out"
for i in $(seq "$n"); do
  m=${machines[i - 1]}
  boxd machine cp "$m:/home/boxd/soak/results.jsonl" "$out/results/soak-$i.jsonl" >/dev/null 2>&1
  boxd machine cp "$m:/home/boxd/soak/vp-run.err" "$out/vp-run-soak-$i.err" >/dev/null 2>&1
done
echo "proxy reloads: $(cat "$out/reloads.txt")"
python3 soak/analyze.py "$out" | tee "$out/report.txt"
exit "${PIPESTATUS[0]}"
