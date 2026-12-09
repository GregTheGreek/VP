#!/usr/bin/env bash
set -uo pipefail
cd "$(dirname "$0")/.."
here=$(pwd)
[[ -f .state/vault/mock-openai-key ]] || { echo "run ./setup.sh first" >&2; exit 1; }
read -ra docker <<<"${DOCKER:-docker}"
docker() { command "${docker[@]}" "$@"; }
docker info >/dev/null 2>&1 || { echo "cannot reach the Docker daemon with '${docker[*]}'; start it, or set DOCKER=\"sudo docker\"" >&2; exit 1; }
vp=../target/release/vp
machine_ip=172.30.99.10 broker_ip=172.30.99.2
[[ -f "$HOME/.cargo/env" ]] && source "$HOME/.cargo/env"
command -v x86_64-linux-musl-gcc >/dev/null || { echo "x86_64-linux-musl-gcc not found: install musl-tools (sudo apt-get install -y musl-tools)" >&2; exit 1; }
rustup target add x86_64-unknown-linux-musl >/dev/null 2>&1
cargo build --quiet --release --target x86_64-unknown-linux-musl --manifest-path ../Cargo.toml || exit 1
vp_static=$here/../target/x86_64-unknown-linux-musl/release/vp

down() {
  docker rm -f vp-machine vp-upstream vp-broker >/dev/null 2>&1
  docker network rm vp-machines vp-egress >/dev/null 2>&1
  $vp revoke --machine lockdown-machine >/dev/null 2>&1
}
down
[[ "${KEEP:-}" == 1 ]] || trap down EXIT

docker network create vp-egress >/dev/null
docker network create --internal --subnet 172.30.99.0/24 vp-machines >/dev/null

export VP_NO_RELOAD=1
$vp machine add lockdown-machine $machine_ip >/dev/null
$vp machine token lockdown-machine --write .state/lockdown-machine.token >/dev/null
$vp grant mock-openai-key --machine lockdown-machine --var OPENAI_API_KEY \
  --host httpbin.org --path '/anything/openai/*' >/dev/null 2>&1
$vp grant mock-github-token --machine lockdown-machine --var GITHUB_TOKEN \
  --host httpbin.org --method GET --path '/anything/github/*' >/dev/null 2>&1
$vp grant mock-webhook-secret --machine lockdown-machine --var WEBHOOK_SECRET \
  --mode passthrough >/dev/null 2>&1
unset VP_NO_RELOAD

docker create --name vp-broker --network vp-egress \
  -v "$here:/tests:ro" -v "$here/.state/events.tsv:/tests/.state/events.tsv" -v "$here/.state/.lock:/tests/.state/.lock" -v "$vp_static:/usr/local/bin/vp:ro" -w /tests \
  -e IRON_PROXY_TUNNEL_LISTEN=$broker_ip:8080 -e VP_OUT=/tmp/iron-proxy.yaml -e VP_NO_RELOAD=1 \
  -e HTTPS_PROXY=http://127.0.0.1:18781 -e HTTP_PROXY=http://127.0.0.1:18781 -e NO_PROXY=localhost,127.0.0.1 \
  -e SSL_CERT_FILE=/tests/.state/upstream/trust.pem -e IRON_PROXY_UPSTREAM_DENY_CIDRS=169.254.169.254/32,fd00:ec2::254/128,fd20:ce::254/128 \
  alpine:3.20 sh -c "vp serve --listen $broker_ip:9094 & IRON_MANAGEMENT_API_KEY=\$(cat .state/mgmt-token) exec .state/bin/iron-proxy -config .state/iron-proxy.yaml" >/dev/null
docker network connect --ip $broker_ip vp-machines vp-broker
docker start vp-broker >/dev/null
docker run -d --name vp-upstream --network container:vp-broker -v "$here:/tests:ro" -w /tests \
  python:3.13-alpine python3 -I fakes/upstream.py 18781 .state/upstream/leaf.crt .state/upstream/leaf.key >/dev/null

docker run -d --name vp-machine --network vp-machines --ip $machine_ip \
  -v "$vp_static:/vp/vp:ro" -v "$here/vp.schema:/vp/vp.schema:ro" \
  -v "$here/.state/ca/ca.crt:/vp/ca.crt:ro" -v "$here/.state/lockdown-machine.token:/vp/token:ro" -e VP_TOKEN_FILE=/vp/token \
  -e VP_PROXY=http://vp-broker:8080 -e VP_BROKER=http://vp-broker:9094 -e VP_CA=/vp/ca.crt -e VP_SCHEMA=/vp/vp.schema \
  node:24-bookworm sleep infinity >/dev/null

for _ in $(seq 20); do docker logs vp-broker 2>&1 | grep -q 'tunnel proxy starting' && break; sleep 0.5; done

real_openai=$(cat .state/vault/mock-openai-key)
real_github=$(cat .state/vault/mock-github-token)
real_webhook=$(cat .state/vault/mock-webhook-secret)
fail=0
on_machine() { docker exec vp-machine bash -c "$1" 2>/dev/null; }
check() {
  if [[ "$3" == "$2" ]]; then echo "PASS  $1"; else echo "FAIL  $1: expected '$2', got '$3'"; fail=1; fi
}
outcome() { local out; if out=$(on_machine "timeout 10 $1"); then echo "$out"; else echo blocked; fi; }

fetch_js='fetch("https://httpbin.org/anything/github/x",{headers:{Authorization:"Bearer "+process.env.GITHUB_TOKEN}}).then(r=>r.json()).then(j=>console.log(Buffer.from(Buffer.from(j.received.Authorization,"base64").toString(),"base64").toString()))'
py='import urllib.request,json,os;r=urllib.request.Request("https://httpbin.org/anything/github/x",headers={"Authorization":"Bearer "+os.environ["GITHUB_TOKEN"]});print((lambda s:__import__("base64").b64decode(__import__("base64").b64decode(s)))(json.load(urllib.request.urlopen(r))["received"]["Authorization"]).decode())'
httpbin_ip=$(getent ahostsv4 httpbin.org | awk 'NR==1{print $1}')

check "through the broker: placeholder swapped (curl)" "Bearer $real_openai" \
  "$(outcome "/vp/vp run -- bash -c 'curl -sf -X POST -H \"Authorization: Bearer \$OPENAI_API_KEY\" https://httpbin.org/anything/openai/v1/chat' | python3 -c 'import json,sys;print((lambda s:__import__(\"base64\").b64decode(__import__(\"base64\").b64decode(s)))(json.load(sys.stdin)[\"received\"][\"Authorization\"]).decode())'")"
check "binding: a placeholder from another machine is rejected" "credential_wrong_machine" \
  "$(outcome "/vp/vp run -- curl -s -X POST -H 'Authorization: Bearer ph_fixture_openai_7f3a9c4e8b21d605' https://httpbin.org/anything/openai/v1/chat | python3 -c 'import json,sys;print(json.load(sys.stdin)[\"error\"])'")"
check "through the broker: placeholder swapped (Node fetch)" "Bearer $real_github" \
  "$(outcome "/vp/vp run -- node -e '$fetch_js'")"
check "through the broker: placeholder swapped (Python)" "Bearer $real_github" \
  "$(outcome "/vp/vp run -- python3 -c '$py'")"
check "bypass: curl ignoring the proxy is blocked" "blocked" \
  "$(outcome "curl -sf --noproxy '*' https://httpbin.org/get")"
check "bypass: hardcoded IP is blocked" "blocked" \
  "$(outcome "curl -sf --noproxy '*' --resolve httpbin.org:443:$httpbin_ip https://httpbin.org/get")"
check "bypass: Node fetch without NODE_USE_ENV_PROXY fails closed" "blocked" \
  "$(outcome "/vp/vp run -- env -u NODE_USE_ENV_PROXY node -e '$fetch_js'")"
npm_install='cd $(mktemp -d) && timeout 120 npm install --no-audit --no-fund --cache ./c is-number >/dev/null 2>&1 && echo installed || echo blocked'
check "install: npm install works through the broker (built-in registry)" "installed" \
  "$(on_machine "/vp/vp run -- bash -c '$npm_install'")"
check "install: the same npm install without the proxy is blocked" "blocked" \
  "$(on_machine "$npm_install")"
check "broker: management API not reachable from the machine" "blocked" \
  "$(outcome "bash -c 'exec 3<>/dev/tcp/vp-broker/9092'")"
check "passthrough: the broker releases the real value into vp run's child" "$real_webhook" \
  "$(outcome "/vp/vp run -- printenv WEBHOOK_SECRET")"
check "root on the machine: no real value in env or on disk" "0" \
  "$(on_machine "{ env; grep -rsIF -e '$real_openai' -e '$real_github' -e '$real_webhook' / --exclude-dir=proc --exclude-dir=sys; } | grep -cF -e '$real_openai' -e '$real_github' -e '$real_webhook'")"

docker logs vp-broker >.state/lockdown-audit.log 2>&1
audit() { VP_AUDIT_LOG=.state/lockdown-audit.log $vp audit "$@" 2>/dev/null; }
check "audit: each swap is attributed to the machine" "3" \
  "$(audit --machine lockdown-machine | awk -F'\t' '$4 == "swapped" && $3 == "lockdown-machine"' | wc -l)"
check "audit: the copied placeholder's rejection names the calling machine" "lockdown-machine" \
  "$(audit --grant ph_fixture_openai_7f3a9c4e8b21d605 | awk -F'\t' '$4 == "rejected:wrong_machine" {print $3}')"
check "audit: the broker's passthrough release to the machine is logged, without the value" "released mock-webhook-secret as WEBHOOK_SECRET 0" \
  "$(audit --machine lockdown-machine | awk -F'\t' '$4 == "released" {print $4, $5}' | tail -1) $(grep -cF "$real_webhook" .state/events.tsv)"

echo
echo "Broker audit for machine lockdown-machine (last 5 events):"
audit --machine lockdown-machine | tail -5 | column -t -s $'\t'
exit $fail
