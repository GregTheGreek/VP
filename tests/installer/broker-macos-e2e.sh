#!/bin/bash
set -uo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
dist=${1:?usage: broker-macos-e2e.sh DIST|get|release DIST}
mode=dist
case $dist in
get) mode=get ;;
release) mode=release; dist=$(cd "${2:?usage: broker-macos-e2e.sh release DIST}" && pwd) ;;
*) dist=$(cd "$dist" && pwd) ;;
esac
[[ $(uname -s) == Darwin ]] || { echo "run this on a Mac" >&2; exit 1; }
ip=100.100.1.1 t=/opt/vp-test
fail=0
check() { if [[ "$3" == "$2" ]]; then echo "PASS  $1"; else echo "FAIL  $1: expected '$2', got '$3'"; fail=1; fi; }
has() { if [[ "$3" == *"$2"* ]]; then echo "PASS  $1"; else echo "FAIL  $1: no '$2' in: $(tail -c 600 <<<"$3")"; fail=1; fi; }
up() { for _ in $(seq "${1:-30}"); do nc -z -G 1 $ip 8080 2>/dev/null && nc -z -G 1 $ip 9094 2>/dev/null && return; sleep 1; done; return 1; }
if [[ $mode == release ]]; then
  install_broker() { release_line "$@"; }
  uninstall_broker() { /usr/local/lib/vp/broker-macos.sh --uninstall "$@" 2>&1; }
elif [[ $mode == get ]]; then
  install_broker() { sh "$here/../install/get.sh" --no-open "$@" 2>&1; }
  uninstall_broker() { /usr/local/lib/vp/broker-macos.sh --uninstall "$@" 2>&1; }
else
  install_broker() { "$here/../install/broker.sh" --dist "$dist" --no-open "$@" 2>&1; }
  uninstall_broker() { "$here/../install/broker.sh" --uninstall "$@" 2>&1; }
fi
echoed='curl -sS -m 20 "https://httpbin.org/anything/$0" -H "Authorization: Bearer $API_TOKEN" | /usr/bin/jq -r --arg p "$API_TOKEN" ".headers.Authorization | split(\$p) | join(\"<placeholder>\")"'
swapped_row() {
  for _ in $(seq 10); do
    vp audit 2>/dev/null | grep -qF "$(printf '\tswapped\tGET httpbin.org/anything/%s\t200' "$1")" && { echo swapped; return; }
    sleep 1
  done
  echo "no swapped row for /anything/$1"
}
swap() {
  local r m
  for _ in 1 2 3 4 5; do
    m=mac-$(openssl rand -hex 4)
    r=$($t/machine/bin/vp run -- sh -c "$echoed" "$m" 2>/dev/null)
    [[ $r == Bearer* ]] && break
    sleep 3
  done
  echo "$r $(swapped_row "$m")"
}
mock_secret() {
  sudo grep -q '^AWS_ENDPOINT_URL_SECRETS_MANAGER=' /etc/vp/broker.env ||
    printf '%s\n' AWS_ENDPOINT_URL_SECRETS_MANAGER=http://127.0.0.1:18790 AWS_ACCESS_KEY_ID=AKIAMOCKSTANDIN00001 \
      AWS_SECRET_ACCESS_KEY=MOCK-aws-standin-signing-key AWS_REGION=us-east-1 VP_AWS_SM_REGION=us-east-1 | sudo tee -a /etc/vp/broker.env >/dev/null
  vp restart >/dev/null 2>&1
  vp secret add mock-openai aws:fixture/openai >/dev/null
}
log_has() { for _ in $(seq "$2"); do sudo grep -q "$1" /var/lib/vp/vp.log && return; sleep 1; done; return 1; }

sudo -v
cd /
sudo mkdir -p /usr/local/bin $t && sudo chown "$(id -un)" $t
cat >$t/tailscale <<'EOF'
#!/bin/sh
case "$*" in
"ip -4") ifconfig lo0 | grep -q 'inet 100.100.1.1 ' && echo 100.100.1.1 || exit 1 ;;
"status --json") echo '{"Self": {"HostName": "macbroker", "DNSName": "macbroker.example.ts.net.", "TailscaleIPs": ["100.100.1.1"], "UserID": 7}, "User": {"7": {"LoginName": "owner@github"}}, "Peer": {}}' ;;
"serve status --json") cat /tmp/vp-test-serve.json 2>/dev/null || echo '{}' ;;
"serve --bg --yes --https=443 http://127.0.0.1:9095") echo '{"Web":{"macbroker.example.ts.net:443":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:9095"}}}}}' >/tmp/vp-test-serve.json ;;
"serve --https=443 off") rm -f /tmp/vp-test-serve.json ;;
*) echo "fake tailscale: $*" >&2; exit 1 ;;
esac
EOF
chmod 755 $t/tailscale && sudo cp $t/tailscale /usr/local/bin/tailscale
cp "$here/fakes/fake-op" "$here/fakes/mock-github.py" "$here/fakes/relay.py" "$here/fakes/mock-aws-sm.py" $t/
sudo ifconfig lo0 alias $ip netmask 255.255.255.255
python3 $t/mock-github.py 18778 20 >$t/mock-github.log 2>&1 & mock=$!; disown
python3 $t/relay.py 18777 18778 & fwd=$!; disown
FAKE_AWS_SM_STORE=$t/aws-sm python3 $t/mock-aws-sm.py 18790 >$t/mock-aws-sm.log 2>&1 & awssm=$!; disown
site=
fwc=/usr/libexec/ApplicationFirewall/socketfilterfw
fw_was=$($fwc --getglobalstate | grep -qiw enabled && echo on || echo off)
signed_was=$($fwc --getallowsigned | grep -i 'downloaded signed' | grep -qiw enabled && echo on || echo off)
for p in $(sudo lsof -nP -iTCP -sTCP:LISTEN -t | sort -u); do
  b=$(ps -o comm= -p "$p") && [[ $b == /* ]] && sudo $fwc --add "$b" >/dev/null && sudo $fwc --unblockapp "$b" >/dev/null
done
sudo $fwc --setallowsignedapp off >/dev/null && sudo $fwc --setglobalstate on >/dev/null
trap 'kill $mock $fwd $awssm 2>/dev/null; sudo kill $(cat $t/relay.pid 2>/dev/null) 2>/dev/null; kill $site 2>/dev/null; sudo rm -rf /opt/vp-test /opt/.fake-op /usr/local/bin/tailscale /tmp/vp-test-serve.json; sudo $fwc --setallowsignedapp $signed_was >/dev/null; sudo $fwc --setglobalstate $fw_was >/dev/null' EXIT

if [[ $mode == release ]]; then
  endpoint=http://127.0.0.1:18787 tr=$t/repo
  mkdir -p $tr $t/site && (cd "$here/.." && tar --exclude ./target --exclude ./.git --exclude ./tests/.state -cf - .) | tar -xf - -C $tr
  gitc() { git -C "$1" -c user.name=e2e -c user.email=e2e@vp.test -c commit.gpgsign=false "${@:2}"; }
  ssh-keygen -q -t ed25519 -N '' -C vp-e2e -f $t/release-key
  ssh-keygen -q -t ed25519 -N '' -C stranger -f $t/stranger-key
  perl -0pi -e "s|release_keys='[^']*'|release_keys='$(cut -d' ' -f1-2 $t/release-key.pub)'|" $tr/install/get.sh
  gitc $tr init -q && gitc $tr add -A && gitc $tr commit -qm e2e
  version=$(sed -n 's/^version = "\(.*\)"$/\1/p' $tr/Cargo.toml | head -1)
  publish() {
    rm -rf $t/stage
    VP_MACOS_UNSIGNED=1 VP_RELEASE_SITE=$endpoint VP_RELEASE_SIGNING_KEY_FILE=${1:-$t/release-key} $tr/install/publish.sh $t/stage "$dist" 2>&1 || return
    rm -rf $t/site/download/v$version $t/site/latest/download
    mkdir -p $t/site/download/v$version $t/site/latest/download
    cp $t/stage/* $t/site/download/v$version/ && cp $t/stage/manifest $t/site/latest/download/
  }
  release_line() { VP_RELEASE_SITE=$endpoint sh $tr/install/get.sh --no-open "$@" 2>&1; }
  (cd $t/site && exec python3 -m http.server 18787 --bind 127.0.0.1 >$t/site.log 2>&1) & site=$!; disown
  has "release: a build signed with another key is not staged" "the signing key isn't in release_keys in install/get.sh" "$(publish $t/stranger-key)"
  has "release: publish signs and stages the build" "staged vp $version" "$(publish)"
  cp $t/site/latest/download/manifest $t/manifest.orig
  sum=$(awk '$2 == "dist/vp-linux-x86_64" { print $1 }' $t/manifest.orig)
  printf x >$t/tampered
  cp $t/tampered $t/site/download/v$version/vp-linux-x86_64
  has "release: a tampered binary is refused" "but the signed release lists $sum; not installing it" "$(release_line)"
  cp "$dist/vp-linux-x86_64" $t/site/download/v$version/vp-linux-x86_64
  sed "s/^\($sum\)  dist\/vp-linux-x86_64$/$(shasum -a 256 $t/tampered | cut -c1-64)  dist\/vp-linux-x86_64/" $t/manifest.orig >$t/site/latest/download/manifest
  has "release: a manifest changed after signing is refused" "not signed with one of vp's release keys" "$(release_line)"
  cp $t/manifest.orig $t/site/latest/download/manifest
fi

lib_was=$(test -d /usr/local/lib && echo kept || echo new)
out=$(umask 077; VP_OP=$t/fake-op OP_SERVICE_ACCOUNT_TOKEN=ops_MOCKtoken install_broker --op-vault fixture-mock --stay-awake)
sed 's/^/  | /' <<<"$out"
has "install: running" "The broker is running" "$out"
has "install: owner page behind tailscale serve, the token on this Mac" "Owner page: https://macbroker.example.ts.net/   (from your other devices you are signed in as owner@github through the tailnet;
  on this Mac, sign in with the owner token" "$out"
check "install: with umask 077, /usr/local/lib ($lib_was; repaired if 0700), the proxy template and SHA256SUMS stay readable" "755 755 644 644" \
  "$(stat -f '%Lp' /usr/local/lib /usr/local/lib/vp /etc/vp/iron-proxy.base.yaml /usr/local/lib/vp/dist/SHA256SUMS | paste -sd' ' -)"
check "install: the licence and third-party notices ship with the broker, readable" "644 644 1 1" \
  "$(stat -f '%Lp' /usr/local/lib/vp/LICENSE /usr/local/lib/vp/THIRD_PARTY_NOTICES | paste -sd' ' -) $(grep -c 'Apache License' /usr/local/lib/vp/LICENSE | head -1 | sed 's/[1-9][0-9]*/1/') $(grep -c '^iron-proxy v' /usr/local/lib/vp/THIRD_PARTY_NOTICES)"
check "install: services loaded" "vp.awake vp.backup vp.proxy vp.serve vp.update" "$(sudo launchctl list | awk '$3 ~ /^vp\./ {print $3}' | sort | paste -sd' ' -)"
check "install: services run as _vp" "_vp _vp" "$(ps -axo user=,command= | awk '/^_vp +\/usr\/local\/lib\/vp\/(iron-proxy -config|vp serve)/ {print $1}' | paste -sd' ' -)"
fw_allows() { for b in /usr/local/lib/vp/vp /usr/local/lib/vp/iron-proxy; do sudo $fwc --listapps | awk -v b="$b" 'f { print; exit } $NF == b { f = 1 }' | grep -c 'Allow incoming'; done | paste -sd' ' -; }
answer() { for p in 9094 8080; do curl -s -m 10 -o /dev/null -w '%{http_code} ' "http://$ip:$p/"; done | xargs; }
check "firewall: on, without downloaded signed software, the installer allows vp and iron-proxy" "1 1" "$(fw_allows)"
check "firewall: the machine endpoint and the proxy answer on the tailnet address, not only accept" "404 400" "$(answer)"
check "wrapper: vp --help needs no sudo (as nobody, without a terminal)" "1" "$(sudo -u nobody /usr/local/bin/vp --help </dev/null 2>&1 | grep -c '^usage:')"
check "wrapper: a command's --help shows only that command's forms" "1 0" \
  "$(sudo -u nobody /usr/local/bin/vp connect --help </dev/null 2>&1 | grep -c '^  vp connect list') $(sudo -u nobody /usr/local/bin/vp connect --help </dev/null 2>&1 | grep -c '^  vp grant')"
check "wrapper: admins run vp check, vp version and vp update status without a password" "1" \
  "$(sudo /usr/sbin/visudo -cqf /etc/sudoers.d/vp && sudo grep -c '^%admin ALL=(root) NOPASSWD: /usr/local/lib/vp/launch cli check, /usr/local/lib/vp/launch cli check --json, /usr/local/lib/vp/launch cli version, /usr/local/lib/vp/launch cli --version, /usr/local/lib/vp/launch cli update status$' /etc/sudoers.d/vp)"
for b in /usr/local/lib/vp/vp /usr/local/lib/vp/iron-proxy; do sudo $fwc --remove $b >/dev/null; done
out=$(vp restart 2>&1)
has "firewall: without vp's rule vp check names the held endpoint" "fail  endpoint: $ip:9094 accepts connections but never answers them" "$out"
install_broker >/dev/null
check "firewall: re-running the installer allows them again and both answer" "1 1 404 400" "$(fw_allows) $(answer)"
check "install: listeners on the tailnet address, the rest on loopback" \
  "$ip:8080 127.0.0.1:9090 127.0.0.1:9092 $ip:9094 127.0.0.1:9095" \
  "$(sudo lsof -nP -iTCP -sTCP:LISTEN -u _vp | awk '{print $9}' | grep -E ':(8080|909[0-5])$' | sort -u -t: -k2 -n | paste -sd' ' -)"
check "install: state and settings private, and no backup key on this Mac" "drwx------ _vp -rw------- root absent" \
  "$(sudo stat -f '%Sp %Su' /var/lib/vp /etc/vp/broker.env | paste -sd' ' -) $(sudo test -e /etc/vp/backup.key && echo present || echo absent)"
check "install: the token is in broker.env only" "1" "$(sudo grep -c '^OP_SERVICE_ACCOUNT_TOKEN=ops_MOCKtoken$' /etc/vp/broker.env)"
check "install: the first backup" "1" "$(log_has 'backup run.* ok' 20 && echo 1)"
check "install: --stay-awake: caffeinate -s holds PreventSystemSleep" "1" \
  "$(pmset -g assertions | grep -c "pid $(pgrep -u root -fx '/usr/bin/caffeinate -s')(caffeinate).*PreventSystemSleep")"
as_owner=(-H 'Host: macbroker.example.ts.net' -H 'Tailscale-User-Login: owner@github')
code() { curl -s -o /dev/null -w '%{http_code}' "$@"; }
check "owner page: a login sent by a local process that isn't tailscaled is refused (this user, nobody)" "401 401" \
  "$(code "${as_owner[@]}" -H 'X-Forwarded-For: 100.100.9.9' http://127.0.0.1:9095/api/state) $(sudo -u nobody curl -s -o /dev/null -w '%{http_code}' "${as_owner[@]}" -H 'X-Forwarded-For: 100.100.9.9' http://127.0.0.1:9095/api/state)"
sudo sh -c "echo \$\$ >$t/relay.pid; exec python3 $t/relay.py 19098 9095" >/dev/null 2>&1 &
for _ in $(seq 50); do curl -s -o /dev/null http://127.0.0.1:19098/ && break; sleep 0.1; done
check "owner page: through tailscale serve (root), the owner's login signs in from another device, not eve's" "200 401" \
  "$(for l in owner@github eve@github; do curl -s -o /dev/null -w '%{http_code} ' -H 'Host: macbroker.example.ts.net' -H "Tailscale-User-Login: $l" -H 'X-Forwarded-For: 100.100.9.9' http://127.0.0.1:19098/api/state; done | xargs)"
check "owner page: through tailscale serve from this Mac itself (its tailnet address, loopback) is refused" "401 401" \
  "$(code "${as_owner[@]}" -H "X-Forwarded-For: $ip" http://127.0.0.1:19098/api/state) $(code "${as_owner[@]}" -H 'X-Forwarded-For: 127.0.0.1' http://127.0.0.1:19098/api/state)"

mock_secret
code=$(vp machine add macmachine $ip 2>&1 | grep -m1 -oE 'vpe_[0-9a-f]+')
out=$(umask 077; curl -sS -H "Authorization: Bearer $code" http://$ip:9094/v1/install |
  sed -e "s#/usr/local/bin#$t/machine/bin#g" -e "s#/usr/local/lib/vp#$t/machine/lib#g" -e "s#/etc/vp#$t/machine/etc#g" | sh 2>&1)
has "machine: enrolled" "vp is set up: this is machine macmachine" "$out"
check "machine: with umask 077, the directories it creates are 755" "755 755 755" "$(stat -f '%Lp' $t/machine $t/machine/lib $t/machine/bin | paste -sd' ' -)"
vp grant mock-openai --machine macmachine --var API_TOKEN --host httpbin.org --path '/anything/*' >/dev/null 2>&1
sleep 3
check "machine: vp run swaps the placeholder" "Bearer <placeholder> swapped" "$(swap)"
$t/machine/bin/vp up --port 17080 >$t/up.log 2>&1 & upid=$!
for _ in $(seq 30); do [[ -s ~/.config/vp/env ]] && break; sleep 0.5; done
relay_swap() { for _ in 1 2 3 4 5; do m=mac-$(openssl rand -hex 4); r=$(bash -c ". ~/.config/vp/env; $echoed" "$m" 2>/dev/null); [[ $r == Bearer* ]] && break; sleep 3; done; echo "$r $(swapped_row "$m")"; }
check "vp up: its relay swaps for the user that started it" "Bearer <placeholder> swapped" "$(relay_swap)"
check "vp up: its relay refuses another local user (nobody), for the catalog and as a proxy" "relay_refused relay_refused" \
  "$(sudo -u nobody curl -s -m 10 http://127.0.0.1:17080/v1/catalog | /usr/bin/jq -r .error) $(sudo -u nobody curl -s -m 10 -x http://127.0.0.1:17080 http://httpbin.org/anything/mac | /usr/bin/jq -r .error)"
kill $upid
check "owner page: a login sent by a local process grants nothing" "401 0" \
  "$(code "${as_owner[@]}" -H 'Origin: https://macbroker.example.ts.net' -d 'secret=mock-openai&machine=macmachine&host=httpbin.org&var=FORGED_TOKEN' http://127.0.0.1:9095/api/grant) $(vp list 2>/dev/null | grep -c FORGED_TOKEN)"

echo VP_LOG_MAX=2K | sudo tee -a /etc/vp/broker.env >/dev/null
sudo launchctl kickstart -k system/vp.proxy && up
for _ in 1 2 3; do swap >/dev/null; done
check "logs: audit.log rotated" "1" "$(sudo test -f /var/lib/vp/audit.log.1 && echo 1)"

printf '%s\n' VP_OP=$t/fake-op FAKE_OP_STORE=/var/lib/vp/fake-op VP_GITHUB_URL=http://127.0.0.1:18777 VP_GITHUB_API_URL=http://127.0.0.1:18777 |
  sudo tee -a /etc/vp/broker.env >/dev/null
pids() { echo "$(pgrep -u _vp -f '^/usr/local/lib/vp/vp supervise proxy') $(pgrep -u _vp -f '^/usr/local/lib/vp/vp serve')"; }
moved() { local a=$1 b=$2; [[ ${a% *} == "${b% *}" ]] && printf 'proxy-same ' || printf 'proxy-new '; [[ ${a#* } == "${b#* }" ]] && echo serve-same || echo serve-new; }
before=$(pids)
out=$(vp restart serve 2>&1)
sed 's/^/  | /' <<<"$out"
check "restart: vp restart serve restarts only vp serve, then prints vp check" "proxy-same serve-new 1" "$(moved "$before" "$(pids)") $(grep -c '^ok    proxy' <<<"$out")"
has "restart: vp check names the store and whether it answers" "ok    store: 1Password (fixture-mock) answers" "$out"
sudo install -d -o _vp -g _vp /opt/.fake-op
has "wrapper: vp op list reads the store settings in broker.env" "op://fixture-mock/" "$(vp op list 2>&1)"
has "wrapper: vp store list too" "# 1Password (fixture-mock, active)" "$(vp store list 2>&1)"
before=$(pids)
vp restart >/dev/null 2>&1
check "restart: vp restart restarts both services" "proxy-new serve-new" "$(moved "$before" "$(pids)")"
check "restart: no message suggests a multi-target kickstart" "" "$(grep -lE 'kickstart (-k )?system/vp\.[a-z]+ system/' /usr/local/bin/vp /usr/local/lib/vp/vp /usr/local/lib/vp/broker-macos.sh)"
before=$(pids)
check "restart: the owner page asks for a restart" "200" "$(code -X POST -H "Authorization: Bearer $(sudo cat /var/lib/vp/ui-token)" http://127.0.0.1:9095/api/restart)"
for _ in $(seq 30); do sleep 1; [[ $(moved "$before" "$(pids)") == "proxy-new serve-new" ]] && up && break; done
check "restart: from the owner page both services restart, without root, and it is in the audit log" "proxy-new serve-new 1" \
  "$(moved "$before" "$(pids)") $(vp audit | grep -c 'restarted.*from the owner page by the owner token')"
sudo sh -c 'set -a; . /etc/vp/broker.env; set +a; cd /var/lib/vp; sudo -E -u _vp env VP_STATE=/var/lib/vp /usr/local/lib/vp/vp connect github gh-mock --client-id Iv1.mock' >/dev/null 2>&1
has "oauth: connected" "gh-mock" "$(vp connect list 2>&1)"
pid=$(pgrep -u _vp -f '^/usr/local/lib/vp/vp serve')
sudo kill -STOP "$pid"; sleep 30
kill $fwd; sudo kill -CONT "$pid"
check "sleep: on wake without network the renewal fails" "1" "$(log_has 'gh-mock: POST' 10 && echo 1)"
python3 $t/relay.py 18777 18778 & fwd=$!; disown
site=
check "sleep: it renews by itself once GitHub answers" "1" "$(log_has 'refreshed gh-mock' 90 && echo 1)"

sudo ifconfig lo0 -alias $ip; sleep 3
has "address gone: vp run refuses" "proxy unreachable" "$($t/machine/bin/vp run -- true 2>&1)"
sudo ifconfig lo0 alias $ip netmask 255.255.255.255
check "address back: the broker answers again" "1" "$(up && echo 1)"

for l in vp.proxy vp.serve vp.backup vp.awake; do sudo launchctl bootout system/$l; done
sudo ifconfig lo0 -alias $ip
for l in vp.proxy vp.serve vp.backup vp.awake; do sudo launchctl bootstrap system /Library/LaunchDaemons/$l.plist; done
sleep 10
sudo ifconfig lo0 alias $ip netmask 255.255.255.255
check "boot: up once the tailnet address appears" "1" "$(up 20 && echo 1)"
check "boot: vp run swaps again" "Bearer <placeholder> swapped" "$(swap)"

ca=$(sudo shasum -a 256 /var/lib/vp/ca/ca.crt)
has "upgrade: re-run" "The broker is running" "$(install_broker)"
check "upgrade: CA kept" "$ca" "$(sudo shasum -a 256 /var/lib/vp/ca/ca.crt)"
check "upgrade: 1Password settings kept" "2" "$(sudo grep -c '^OP_SERVICE_ACCOUNT_TOKEN=\|^VP_OP_VAULT=' /etc/vp/broker.env)"
check "upgrade: still awake (--stay-awake kept)" "1" "$(test -f /Library/LaunchDaemons/vp.awake.plist && echo 1)"
check "upgrade: vp run swaps" "Bearer <placeholder> swapped" "$(swap)"
out=$(VAULT_ADDR=http://127.0.0.1:18299 VAULT_TOKEN='hvs.MOCK x' VP_VAULT_MOUNT=secret VAULT_NAMESPACE= install_broker --store vault)
has "store: --store vault names the store in the summary" "Vault: http://127.0.0.1:18299, mount secret" "$out"
check "store: its settings are in broker.env, quoted where needed, 1Password kept" "VAULT_ADDR=http://127.0.0.1:18299|VAULT_TOKEN='hvs.MOCK x'|VP_VAULT_MOUNT=secret|2" \
  "$(sudo grep -E '^(VAULT_ADDR|VAULT_TOKEN|VP_VAULT_MOUNT)=' /etc/vp/broker.env | sort | paste -sd'|' -)|$(sudo grep -c '^OP_SERVICE_ACCOUNT_TOKEN=\|^VP_OP_VAULT=' /etc/vp/broker.env)"
check "store: the broker still swaps" "Bearer <placeholder> swapped" "$(swap)"
check "version: the broker's vp says its version" "1" "$(/usr/local/bin/vp version | grep -c '^vp [0-9.]* (broker)$')"
if [[ $mode == dist ]]; then
  mv "$dist/vp-linux-x86_64" "$dist/x" && printf x >"$dist/vp-linux-x86_64"
  has "upgrade: a tampered build is refused" "not installing it" "$(install_broker)"
  mv "$dist/x" "$dist/vp-linux-x86_64"
fi

out=$(uninstall_broker)
check "uninstall: no services, binaries or listeners" "0 0 0" \
  "$(sudo launchctl list | grep -c ' vp\.') $(ls /usr/local/lib/vp /usr/local/bin/vp 2>/dev/null | wc -l | tr -d ' ') $(sudo lsof -nP -iTCP -sTCP:LISTEN | grep -c ':\(8080\|909[0-5]\) ')"
check "uninstall: tailscale serve removed" "{}" "$(tailscale serve status --json)"
check "uninstall: state kept" "1" "$(sudo test -f /var/lib/vp/ca/ca.key && echo 1)"
has "re-install: running on the kept state" "The broker is running" "$(install_broker)"
check "re-install: CA kept, vp run swaps" "$ca Bearer <placeholder> swapped" "$(sudo shasum -a 256 /var/lib/vp/ca/ca.crt) $(swap)"
if [[ $mode == release ]]; then
  upd() { sudo /usr/local/lib/vp/update.sh "$@" 2>&1; }
  installed_key() { awk '{ print $1 }' /etc/vp/update/installed; }
  next_release() {
    sleep 1
    sed -i '' "s/^description = .*/description = \"$1\"/" $tr/Cargo.toml
    gitc $tr commit -qam "$1"
    sed -i '' "s/^key .*/key $($tr/install/build-key.sh)/" $tr/install/broker-builds.sha256
    $tr/install/build-key.sh
  }
  check "update: the install line pins the release key, loads the daily job, and updates are off" "$(cut -d' ' -f1-2 $t/release-key.pub) 1 off" \
    "$(cut -d' ' -f1-2 /etc/vp/update/release.pub) $(sudo launchctl print system/vp.update >/dev/null 2>&1 && echo 1) $(sudo grep -qx on /etc/vp/update/auto 2>/dev/null && echo on || echo off)"
  first=$(installed_key)
  ssh-keygen -q -t ed25519 -N '' -C vp-e2e-next -f $t/next-key
  pins=$(cut -d' ' -f1-2 $t/release-key.pub $t/next-key.pub)
  perl -0pi -e "s|release_keys='[^']*'|release_keys='$pins'|" $tr/install/get.sh
  second=$(next_release "e2e mac release")
  has "update: a newer release publishes" "staged vp $version" "$(publish)"
  upd check >/dev/null
  has "update: vp version says it is out, and installs nothing while off" "is out; install it with: vp update (vp update on installs new releases by itself)" "$(vp version)"
  check "update: still the first release" "$first" "$(installed_key)"
  has "update: a plain vp update installs it on a Mac with automatic updates off, from a folder the vp user can't read" "updated to broker-$second" \
    "$(cd "$HOME" && sudo vp update 2>&1)"
  check "update: the broker now pins the release keys the installed release lists" "$pins" "$(cut -d' ' -f1-2 /etc/vp/update/release.pub)"
  check "update: and the vp user's shell never starts in that folder" "0" "$(grep -c 'getcwd' <<<"$(cd "$HOME" && sudo vp update status 2>&1; cd "$HOME" && sudo vp update 2>&1)")"
  has "update: vp update on" "Automatic updates are on" "$(upd on)"
  check "update: the CA kept, and vp run swaps after the update" "$ca Bearer <placeholder> swapped" "$(sudo shasum -a 256 /var/lib/vp/ca/ca.crt) $(swap)"
  has "update: vp update back returns to the first release" "Back on broker-$first" "$(upd back)"
  check "update: and vp run swaps there too" "Bearer <placeholder> swapped" "$(swap)"
fi
uninstall_broker --purge >/dev/null
check "purge: nothing left" "0 no _vp" \
  "$(ls -d /var/lib/vp /var/lib/vp-backups /etc/vp /usr/local/lib/vp /Library/LaunchDaemons/vp.* 2>/dev/null | wc -l | tr -d ' ') $(dscl . -read /Users/_vp >/dev/null 2>&1 && echo _vp || echo no _vp)"
if [[ $mode == release ]]; then
  plain=$(VP_RELEASE_SITE=$endpoint sh $tr/install/get.sh 2>&1)
  has "plain line: with no options it installs the broker" "The broker is running" "$plain"
  has "plain line: it hands off to the setup page" "Next: the setup page walks you through the rest: https://macbroker.example.ts.net/setup" "$plain"
  check "plain line: the setup page answers, with setup steps still to do" "200 true" \
    "$(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:9095/setup) $(curl -s -H "Authorization: Bearer $(sudo cat /var/lib/vp/ui-token)" http://127.0.0.1:9095/api/setup | jq -r '.next != ""')"
  uninstall_broker --purge >/dev/null
  feed_sum() { awk -v f="$1" '$2 == f { print $1 }' $t/site/latest/download/manifest; }
  arch=$([[ $(sysctl -n hw.optional.arm64 2>/dev/null) == 1 ]] && echo arm64 || echo x86_64)
  pkg_key=$(sed -n 's/^key //p' $t/site/latest/download/manifest)
  curl -s -o $t/vp.pkg $endpoint/download/v$version/vp-macos.pkg
  check "pkg: the release serves the installer the signed manifest lists" "$(feed_sum dist/vp-macos.pkg)" "$(shasum -a 256 $t/vp.pkg | cut -c1-64)"
  out=$(sudo installer -pkg $t/vp.pkg -target / 2>&1)
  has "pkg: Installer runs it as root, without a terminal" "The install was successful." "$out"
  check "pkg: the broker runs, its services as _vp" "1 _vp _vp" \
    "$(up && echo 1) $(ps -axo user=,command= | awk '/^_vp +\/usr\/local\/lib\/vp\/(iron-proxy -config|vp serve)/ {print $1}' | paste -sd' ' -)"
  check "pkg: it pins the release key, the site and the release as the install line does" \
    "$pins|$endpoint|$pkg_key" \
    "$(cut -d' ' -f1-2 /etc/vp/update/release.pub)|$(cat /etc/vp/update/site)|$(installed_key)"
  check "pkg: it installs the manifest's broker and iron-proxy for this Mac" "$(feed_sum dist/vp-broker-darwin-$arch) $(feed_sum dist/iron-proxy-darwin-$arch)" \
    "$(shasum -a 256 /usr/local/lib/vp/vp /usr/local/lib/vp/iron-proxy | cut -c1-64 | paste -sd' ' -)"
  check "pkg: no password manager is set and Installer keeps no receipt" "0 0" \
    "$(sudo grep -c '^OP_SERVICE_ACCOUNT_TOKEN=\|^BWS_ACCESS_TOKEN=\|^VAULT_TOKEN=\|^VP_AWS_SM_REGION=' /etc/vp/broker.env) $(pkgutil --pkgs | grep -c gregthegreek)"
  check "pkg: the owner page serves the setup page it opens" "200" "$(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:9095/setup)"
  check "pkg: running it again keeps the broker's CA" "$(sudo shasum -a 256 /var/lib/vp/ca/ca.crt) 1" \
    "$(sudo installer -pkg $t/vp.pkg -target / >/dev/null 2>&1; sudo shasum -a 256 /var/lib/vp/ca/ca.crt) $(up && echo 1)"
  third=$(next_release "e2e mac pkg release")
  has "pkg update: a newer release publishes" "staged vp $version" "$(publish)"
  has "pkg update: vp update on" "Automatic updates are on" "$(upd on)"
  has "pkg update: the signed release updates a broker the installer put there" "updated to broker-$third" "$(upd now)"
  check "pkg update: to the manifest's binaries" "$(feed_sum dist/vp-broker-darwin-$arch)" "$(shasum -a 256 /usr/local/lib/vp/vp | cut -c1-64)"
  uninstall_broker --purge >/dev/null
  check "pkg uninstall: nothing left" "0 no _vp" \
    "$(ls -d /var/lib/vp /var/lib/vp-backups /etc/vp /usr/local/lib/vp /usr/local/bin/vp /Library/LaunchDaemons/vp.* 2>/dev/null | wc -l | tr -d ' ') $(dscl . -read /Users/_vp >/dev/null 2>&1 && echo _vp || echo no _vp)"
fi

pub=198.51.100.7
sudo ifconfig lo0 alias $pub netmask 255.255.255.255
has "no-tailnet: a public --ip without --no-tailnet is refused" "is a public address" "$(install_broker --ip $pub)"
has "no-tailnet: without --ip it detects the public address and uses TLS" "vp-setup: ok network=public broker=https://" "$(install_broker --no-tailnet)"
out=$(umask 077; install_broker --ip $pub --no-tailnet)
sed 's/^/  | /' <<<"$out"
has "no-tailnet: running, TLS only" "No tailnet: both take TLS only" "$out"
check "no-tailnet: proxy and machine endpoint on the public address, the owner page on loopback" \
  "$pub:8080 127.0.0.1:9090 127.0.0.1:9092 $pub:9094 127.0.0.1:9095" \
  "$(sudo lsof -nP -iTCP -sTCP:LISTEN -u _vp | awk '{print $9}' | grep -E ':(8080|909[0-5])$' | sort -u -t: -k2 -n | paste -sd' ' -)"
check "no-tailnet: the certificate is the broker CA's, for the public address, private to _vp" "1 drwx------ _vp" \
  "$(sudo /usr/bin/openssl verify -CAfile /var/lib/vp/ca/ca.crt /var/lib/vp/tls/server.crt | grep -c ': OK$') $(sudo stat -f '%Sp %Su' /var/lib/vp/tls)"
check "no-tailnet: both wrapper branches and broker.env say https" "2 1" \
  "$(grep -c "VP_BROKER=https://$pub:9094" /usr/local/bin/vp) $(sudo grep -c "^VP_BROKER=https://$pub:9094$" /etc/vp/broker.env)"
check "no-tailnet: plain HTTP to the machine endpoint and the proxy gets no answer" "000 000" \
  "$(curl -s -m 5 -o /dev/null -w '%{http_code}' http://$pub:9094/v1/env) $(curl -s -m 5 -x http://$pub:8080 -o /dev/null -w '%{http_code}' https://httpbin.org/get)"
mock_secret
line=$(vp machine add macany any 2>&1 | grep -m1 "^ *curl -sS --pinnedpubkey 'sha256//.* https://$pub:9094/v1/install | sh$")
check "no-tailnet: vp machine add NAME any prints a pinned https install line" "1" "$([[ -n $line ]] && echo 1)"
sudo rm -rf $t/machine
out=$(umask 077; eval "${line% | sh}" | sed -e "s#/usr/local/bin#$t/machine/bin#g" -e "s#/usr/local/lib/vp#$t/machine/lib#g" -e "s#/etc/vp#$t/machine/etc#g" | sh 2>&1)
has "no-tailnet: the machine enrolls over the pinned line" "vp is set up: this is machine macany" "$out"
vp grant mock-openai --machine macany --var API_TOKEN --host httpbin.org --path '/anything/*' >/dev/null 2>&1
sleep 3
check "no-tailnet: vp run swaps over TLS" "Bearer <placeholder> swapped" "$(swap)"
has "no-tailnet: vp grant refuses an http:// host" "doesn't swap a real value into plain HTTP" "$(vp grant mock-openai --machine macany --var X --host http://httpbin.org 2>&1)"
check "no-tailnet: a re-run keeps the certificate" "$(sudo shasum -a 256 /var/lib/vp/tls/server.crt)" \
  "$(install_broker --ip $pub --no-tailnet >/dev/null; sudo shasum -a 256 /var/lib/vp/tls/server.crt)"
uninstall_broker --purge >/dev/null
sudo ifconfig lo0 -alias $pub

sudo ifconfig lo0 -alias $ip

[[ $fail == 0 ]] && echo "ALL PASS" || { echo "SOME FAILED"; exit 1; }
