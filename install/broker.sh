#!/usr/bin/env bash
set -euo pipefail
[[ $(uname -s) != Darwin ]] || exec "$(dirname "$0")/broker-macos.sh" "$@"
repo=$(cd "$(dirname "$0")/.." && pwd)
ip= owner= ui_url= store= dist= notailnet= bind= env_port=9094 proxy_port=8080 kept=() network=auto paste_key= yes= net= warnings=()
while [[ $# -gt 0 ]]; do
  case $1 in
  --ip) ip=${2:?--ip needs an address}; kept+=("$1" "$2"); shift 2 ;;
  --owner) owner=${2:?--owner needs a tailnet login, such as you@github}; kept+=("$1" "$2"); shift 2 ;;
  --ui-url) ui_url=${2:?--ui-url needs a URL}; kept+=("$1" "$2"); shift 2 ;;
  --store) store=${2:?--store needs op, bws, vault or aws}; shift 2 ;;
  --dist) dist=$(cd "${2:?--dist needs a directory}" && pwd); shift 2 ;;
  --no-tailnet) notailnet=1; kept+=("$1"); shift ;;
  --bind) bind=${2:?--bind needs an address of this machine}; kept+=("$1" "$2"); shift 2 ;;
  --public-port) env_port=${2:?--public-port needs a port}; kept+=("$1" "$2"); shift 2 ;;
  --public-proxy-port) proxy_port=${2:?--public-proxy-port needs a port}; kept+=("$1" "$2"); shift 2 ;;
  --network) network=${2:?--network needs auto, tailnet, public, private or local}; kept+=("$1" "$2"); shift 2 ;;
  --key) paste_key=${2:?--key needs a name for the key, such as anthropic}; shift 2 ;;
  --yes) yes=1; shift ;;
  *) echo "usage: install/broker.sh [--network auto|tailnet|public|private|local] [--ip ADDR] [--no-tailnet [--bind ADDR] [--public-port PORT] [--public-proxy-port PORT]] [--owner LOGIN] [--ui-url URL] [--store op|bws|vault|aws] [--key NAME] [--yes] [--dist DIR]" >&2; exit 2 ;;
  esac
done
[[ $(id -u) != 0 || -n ${VP_UPDATING:-} ]] || { echo "run as a user with sudo, not as root (the build runs as you)" >&2; exit 1; }
arch=$(uname -m)
[[ $arch != arm64 ]] || arch=aarch64
umask 022
[[ -d /run/systemd/system ]] || { echo "this needs systemd" >&2; exit 1; }
again=${VP_AGAIN:-$repo/install/broker.sh}
env_get() { sudo sed -n "s/^$1=//p" /etc/vp/broker.env 2>/dev/null | tail -1 | tr -d "'\"" || true; }
envkeys=() envvals=()
tty=
{ : </dev/tty; } 2>/dev/null && tty=1
env_has() { local k; for k in ${envkeys[@]+"${envkeys[@]}"}; do [[ $k == "$1" ]] && return 0; done; return 1; }
env_set() { env_has "$1" || { envkeys+=("$1"); envvals+=("$2"); }; }
ask() {
  local key=$1 label=$2 hidden=${3:-} v
  env_has "$key" && return 0
  v=${!key:-}
  if [[ -z $v && -n $tty ]]; then
    printf '%s%s: ' "$label" "${hidden:+ (input hidden)}" >/dev/tty
    if [[ -n $hidden ]]; then IFS= read -rs v </dev/tty || true; echo >/dev/tty; else IFS= read -r v </dev/tty || true; fi
  fi
  [[ $v != *"'"* && $v != *'\'* && $v != *$'\n'* ]] || { echo "$key can't hold ', \\ or a line break" >&2; exit 1; }
  [[ -z $v ]] || env_set "$key" "$v"
}
need_cli() { command -v "${!1:-$2}" >/dev/null || { echo "$3 needs its command-line tool \`$2\` on this broker, and it isn't installed. Install it ($4), then run this line again." >&2; exit 1; }; }
ask_store() {
  case $1 in
  op)
    need_cli VP_OP op 1Password "https://developer.1password.com/docs/cli/get-started/"
    ask OP_SERVICE_ACCOUNT_TOKEN "1Password service account token for vp (Enter to skip)" hidden
    ask VP_OP_VAULT "Its 1Password vault for vp (VP_OP_VAULT)" ;;
  bws)
    need_cli VP_BWS bws "Bitwarden Secrets Manager" "install bws from https://github.com/bitwarden/sdk-sm/releases?q=bws into /usr/local/bin (install/README.md)"
    ask BWS_ACCESS_TOKEN "Bitwarden Secrets Manager machine account access token (Enter to skip)" hidden
    ask VP_BWS_PROJECT "Its project ID (VP_BWS_PROJECT)"
    ask BWS_SERVER_URL "Bitwarden server URL (Enter for bitwarden.com; https://vault.bitwarden.eu for the EU)" ;;
  vault)
    ask VAULT_ADDR "Vault or OpenBao address, such as https://vault.example.com:8200"
    ask VAULT_TOKEN "Vault token for vp (Enter to skip)" hidden
    ask VP_VAULT_MOUNT "Its KV version 2 mount (VP_VAULT_MOUNT), such as secret"
    ask VAULT_NAMESPACE "Vault Enterprise namespace (Enter for none)" ;;
  aws)
    need_cli VP_AWS aws "AWS Secrets Manager" "https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html"
    ask VP_AWS_SM_REGION "AWS Secrets Manager region (VP_AWS_SM_REGION), such as us-east-1"
    ask AWS_ACCESS_KEY_ID "AWS access key ID (Enter to use an instance role or profile instead)"
    ! env_has AWS_ACCESS_KEY_ID || ask AWS_SECRET_ACCESS_KEY "AWS secret access key" hidden ;;
  *) echo "--store: one of op (1Password), bws (Bitwarden Secrets Manager), vault (Vault or OpenBao), aws (AWS Secrets Manager)" >&2; exit 2 ;;
  esac
}
pick_store() {
  local n
  printf '%s\n' 'Where are the keys vp should hand out?' '  1) Paste an API key now: this broker keeps it, no password manager needed' '  2) 1Password' \
    '  3) Bitwarden Secrets Manager' '  4) HashiCorp Vault or OpenBao' '  5) AWS Secrets Manager' \
    "  Enter) later, in the setup page on the owner page" >/dev/tty
  IFS= read -r -p 'Choice: ' n </dev/tty || true
  case $n in 2) store=op ;; 3) store=bws ;; 4) store=vault ;; 5) store=aws ;; *) store= ;; esac
  if [[ $n == 1 ]]; then
    IFS= read -r -p 'A name for it (Enter: anthropic): ' paste_key </dev/tty || true
    paste_key=${paste_key:-anthropic}
  fi
}
vp_has_secret() { sudo -u vp env VP_STATE=/var/lib/vp /usr/local/lib/vp/vp secret list 2>/dev/null | cut -f1 | grep -qxF "$1"; }
tailscale_cli() { command -v tailscale || { [[ -x /usr/bin/tailscale ]] && echo /usr/bin/tailscale; } || true; }
warn_hard() {
  local line
  { printf '\n%s\n' '!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!'
    for line in "$@"; do printf '!!  %s\n' "$line"; done
    printf '%s\n\n' '!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!'; } >&2
}
ipv4() { [[ $1 =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; }
detect_network() {
  local ts tsip why route pub n
  case $network in auto | tailnet | public | private | local) ;; *) echo "--network: auto, tailnet, public, private or local, not $network" >&2; exit 2 ;; esac
  if [[ -n $notailnet ]]; then
    [[ $network == auto || $network == public ]] || { echo "--no-tailnet is --network public" >&2; exit 2; }
    network=public
  fi
  if [[ $network == local ]]; then
    [[ -z $ip || $ip == 127.0.0.1 ]] || { echo "--network local listens on 127.0.0.1 only, not --ip $ip" >&2; exit 2; }
    [[ -z $owner ]] || { echo "--network local has no tailnet sign-in: drop --owner" >&2; exit 2; }
    ip=127.0.0.1 net=local
    return
  fi
  if [[ -n $ip ]]; then
    if [[ $network == public ]]; then net=public notailnet=1; elif [[ $ip =~ ^100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\. ]]; then net=tailnet; else net=private; fi
    [[ $net == tailnet || $network != tailnet ]] || { echo "--network tailnet: --ip $ip is not a tailnet address" >&2; exit 2; }
    return
  fi
  ts=$(tailscale_cli)
  tsip=$([[ -n $ts ]] && "$ts" ip -4 2>/dev/null | head -1 || true)
  if [[ -n $tsip && $network != public && $network != private ]]; then
    ip=$tsip net=tailnet
    return
  fi
  if [[ -z $ts ]]; then why="Tailscale isn't installed on this computer"
  elif [[ -z $tsip ]]; then why="Tailscale is installed here but not signed in (sudo tailscale up)"
  else why="you chose --network $network"; fi
  [[ $network != tailnet ]] || { echo "--network tailnet: no tailnet address: $why. Sign in to Tailscale and run the line again." >&2; exit 1; }
  route=$(ip -4 route get 1.1.1.1 2>/dev/null | sed -n 's/.* src \([0-9.]*\).*/\1/p')
  pub=$(curl -fsS --max-time 5 https://api.ipify.org 2>/dev/null || true)
  ipv4 "$pub" || pub=
  if [[ $network == auto && -n $pub && -n $route && $pub != "$route" && -n $tty && -z $yes ]]; then
    printf '%s\n' "No tailnet: $why. Where are the machines that will use this broker?" \
      "  1) Anywhere on the internet: this computer's traffic leaves from $pub (TLS, a token per machine)" \
      "  2) On this computer's own network: they reach it at $route" \
      "  Or type the public address machines reach it at, if it isn't $pub (on some clouds the way in differs)" >/dev/tty
    IFS= read -r -p 'Choice (Enter: 1): ' n </dev/tty || true
    if ipv4 "$n"; then pub=$n network=public; elif [[ $n == 2 ]]; then network=private; else network=public; fi
  fi
  if [[ $network == private || -z $pub ]]; then
    [[ $network != public ]] || { echo "--network public: could not find this computer's public address; pass --ip ADDR" >&2; exit 1; }
    [[ -n $route ]] || { echo "no tailnet and no network address here: $why. Pass --ip ADDR" >&2; exit 1; }
    ip=$route net=private
    warn_hard "WARNING: NO TAILNET. $why." \
      "Machines must reach this broker at $ip on this computer's own network, without a tailnet." \
      "That works for machines on the same network only, and its traffic there is plain HTTP." \
      "To use Tailscale instead: install it, sign in, and run this line again."
  else
    ip=$pub net=public notailnet=1
    warn_hard "WARNING: NO TAILNET. $why." \
      "Machines will reach this broker over the internet at $ip, on ports $proxy_port and $env_port." \
      "Both take TLS only and every machine needs its own token, but anyone can see they're there." \
      "To use Tailscale instead: install it, sign in, and run this line again."
  fi
  warnings+=(no-tailnet)
}
env_with_stores() {
  local i
  local -a drop=()
  for i in ${envkeys[@]+"${!envkeys[@]}"}; do drop+=(-e "^${envkeys[i]}="); done
  if ((${#drop[@]})); then grep -v "${drop[@]}" || true; else cat; fi
  for i in ${envkeys[@]+"${!envkeys[@]}"}; do
    if [[ ${envvals[i]} =~ ^[A-Za-z0-9._=:/@+-]+$ ]]; then echo "${envkeys[i]}=${envvals[i]}"; else echo "${envkeys[i]}='${envvals[i]}'"; fi
  done
}
stores_summary() {
  local cli
  [[ -z $(env_get OP_SERVICE_ACCOUNT_TOKEN) ]] || { cli=$(command -v op || true); echo "1Password: vault $(env_get VP_OP_VAULT)${cli:+, op at $cli}${cli:- (install its CLI: $1)}"; }
  [[ -z $(env_get BWS_ACCESS_TOKEN) ]] || { cli=$(command -v bws || true); echo "Bitwarden: project $(env_get VP_BWS_PROJECT)${cli:+, bws at $cli}${cli:- (install bws into /usr/local/bin: install/README.md)}"; }
  [[ -z $(env_get VP_VAULT_MOUNT) ]] || echo "Vault: $(env_get VAULT_ADDR), mount $(env_get VP_VAULT_MOUNT)"
  [[ -z $(env_get VP_AWS_SM_REGION) ]] || { cli=$(command -v aws || true); echo "AWS Secrets Manager: $(env_get VP_AWS_SM_REGION)${cli:+, aws at $cli}${cli:- (install the AWS CLI)}"; }
  [[ -n $(env_get OP_SERVICE_ACCOUNT_TOKEN)$(env_get BWS_ACCESS_TOKEN)$(env_get VP_VAULT_MOUNT)$(env_get VP_AWS_SM_REGION) ]] ||
    echo "Password manager: none connected yet; add one with $again --store op|bws|vault|aws"
}
detect_network
[[ -n $store || -n $paste_key || -z $tty ]] || sudo test -f /etc/vp/broker.env || pick_store
[[ -z $store ]] || ask_store "$store"
[[ $ip =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "--ip: $ip is not an IPv4 address" >&2; exit 1; }
IFS=. read -r o1 o2 _ <<<"$ip"
public=$(python3 -c 'import ipaddress, sys; a = ipaddress.ip_address(sys.argv[1]); print("" if a.is_private or a.is_loopback or a in ipaddress.ip_network("100.64.0.0/10") else 1)' "$ip")
[[ -z $public || -n $notailnet ]] || { echo "--ip $ip is a public address: machines would reach the broker over the internet. Use a tailnet or private address, or --no-tailnet (TLS and token-only machines)" >&2; exit 1; }
[[ -z $notailnet ]] || scheme=https
scheme=${scheme:-http}
[[ $env_port =~ ^[0-9]+$ && $proxy_port =~ ^[0-9]+$ ]] || { echo "--public-port and --public-proxy-port take a port number" >&2; exit 1; }
[[ -n $notailnet || ( $env_port == 9094 && $proxy_port == 8080 ) ]] || { echo "--public-port and --public-proxy-port need --no-tailnet" >&2; exit 1; }
[[ -z $bind || -n $notailnet ]] || { echo "--bind needs --no-tailnet" >&2; exit 1; }
local_addr() { ip -4 -o addr show | awk '{ print $4 }' | cut -d/ -f1 | grep -qxF "$1"; }
[[ -z $bind ]] || local_addr "$bind" || { echo "--bind $bind is not an address of this machine" >&2; exit 1; }
if [[ -z $bind ]] && { [[ -z $notailnet ]] || local_addr "$ip"; }; then
  bind=$ip
elif [[ -z $bind ]]; then
  bind=$(ip -4 route get 1.1.1.1 2>/dev/null | sed -n 's/.* src \([0-9.]*\).*/\1/p')
  [[ -n $bind ]] || { echo "--ip $ip is not an address of this machine, and it has no default route to listen on instead" >&2; exit 1; }
  echo "--ip $ip is not an address of this machine (NAT): listening on $bind, the address its default route uses. Forward TCP $proxy_port and $env_port on $ip to 8080 and 9094 on it, or name another with --bind ADDR." >&2
  if [[ $env_port == 9094 && $proxy_port == 8080 && -n $tty && -z $yes ]]; then
    IFS= read -r -p "Which port on $ip reaches port 9094 here? (Enter: 9094) " n </dev/tty || true
    [[ -z $n ]] || env_port=$n
    IFS= read -r -p "And port 8080? (Enter: 8080) " n </dev/tty || true
    [[ -z $n ]] || proxy_port=$n
    [[ $env_port =~ ^[0-9]+$ && $proxy_port =~ ^[0-9]+$ ]] || { echo "a port is a number" >&2; exit 1; }
    [[ $env_port == 9094 && $proxy_port == 8080 ]] || kept+=(--public-port "$env_port" --public-proxy-port "$proxy_port")
  fi
fi
if ((o1 == 100 && o2 >= 64 && o2 < 128)); then ui=$ip; else ui=127.0.0.1; fi
[[ $net == local ]] || read -r dns login < <(tailscale status --json 2>/dev/null | python3 -c '
import json, sys
s = json.load(sys.stdin); me = s.get("Self") or {}
user = (s.get("User") or {}).get(str(me.get("UserID")), {}).get("LoginName", "")
print((me.get("DNSName") or "-").rstrip("."), "-" if me.get("Tags") or not user else user)' 2>/dev/null) || true
[[ ${dns:--} != - ]] || dns=
[[ ${login:--} != - ]] || login=
[[ -n $owner || $net == local ]] || owner=$(sudo sed -n 's/^VP_OWNER=//p' /etc/vp/broker.env 2>/dev/null | tail -1 || true)
[[ -n $owner ]] || owner=$login
[[ -z $ui_url || $ui_url =~ ^https?://[A-Za-z0-9.:-]+/?$ ]] || { echo "--ui-url: $ui_url is not http(s)://HOST[:PORT]" >&2; exit 1; }

if [[ -n $dist ]]; then
  sums=$repo/install/broker-builds.sha256
  clients=$(mktemp -d)
  trap 'rm -rf "$clients"' EXIT
  for f in vp-linux-x86_64 vp-linux-aarch64 vp-darwin-arm64 vp-darwin-x86_64 "vp-broker-linux-$arch" "iron-proxy-linux-$arch"; do
    w=$(awk -v f="$f" '$2 == f { print $1 }' "$sums")
    [[ -f $dist/$f ]] || { echo "$dist has no $f" >&2; exit 1; }
    got=$(sha256sum "$dist/$f" | cut -d' ' -f1)
    [[ -n $w && $got == "$w" ]] || { echo "$f has sha256 $got, but $sums lists ${w:-nothing}; not installing it" >&2; exit 1; }
  done
  cp "$dist"/vp-linux-x86_64 "$dist"/vp-linux-aarch64 "$dist"/vp-darwin-arm64 "$dist"/vp-darwin-x86_64 "$clients/"
  (cd "$clients" && sha256sum vp-darwin-arm64 vp-darwin-x86_64 vp-linux-aarch64 vp-linux-x86_64 >SHA256SUMS)
  own=$dist/vp-broker-linux-$arch proxy=$dist/iron-proxy-linux-$arch
  built="broker-$(awk '$1 == "key" { print $2 }' "$sums"), checked against install/broker-builds.sha256"
else
mkdir -p "$repo/target"
want="$(grep -m1 '^TAG=' "$repo/iron-proxy/build.sh" | cut -d= -f2)+$(grep -m1 '^BUILD=' "$repo/iron-proxy/build.sh" | cut -d= -f2)+$(cat "$repo"/iron-proxy/patches/*.patch | sha256sum | cut -c1-12)"
if [[ ! -x $repo/target/iron-proxy || "$(cat "$repo/target/iron-proxy.version" 2>/dev/null)" != "$want" ]]; then
  echo "building iron-proxy $want"
  "$repo/iron-proxy/build.sh" "$repo/target/iron-proxy" >"$repo/target/iron-proxy.version"
fi
"$repo/install/build-dist.sh" "$repo/target/dist"
clients=$repo/target/dist own=$clients/vp-broker-linux-$arch proxy=$repo/target/iron-proxy
built="install/build-dist.sh reproduces them from this commit, $(git -C "$repo" rev-parse --short HEAD 2>/dev/null || echo "not a git checkout")"
fi
[[ -f $own ]] || { echo "no vp build for this broker's architecture ($arch)" >&2; exit 1; }

url=
if [[ -n $dns && $ui == "$ip" ]]; then
  served=$(sudo tailscale serve status --json 2>/dev/null | python3 -c '
import json, sys
web = (json.load(sys.stdin) or {}).get("Web") or {}
print(((web.get(sys.argv[1] + ":443") or {}).get("Handlers") or {}).get("/", {}).get("Proxy", ""))' "$dns" 2>/dev/null) || served=
  if [[ -n $served && $served != http://127.0.0.1:9095 ]]; then
    echo "tailscale serve already sends https://$dns/ to $served; the owner page stays on $ip:9095 with its token" >&2
  elif echo "setting up tailscale serve: https://$dns/ -> the owner page" &&
    timeout 600 sudo tailscale serve --bg --yes --https=443 http://127.0.0.1:9095; then
    ui=127.0.0.1 url=https://$dns/
  else
    echo "tailscale serve failed (HTTPS certificates off on the tailnet?); the owner page stays on $ip:9095 with its token" >&2
  fi
fi
[[ -n $ui_url ]] || ui_url=${url%/}
[[ -n $ui_url || $ui == 127.0.0.1 ]] || ui_url=http://$ui:9095

id vp >/dev/null 2>&1 || sudo useradd --system --home-dir /var/lib/vp --no-create-home --shell /usr/sbin/nologin vp
sudo install -d -m 755 /usr/local/lib/vp /etc/vp
sudo install -d -m 700 -o vp -g vp /var/lib/vp /var/lib/vp/ca /var/lib/vp/vault /var/lib/vp-backups /etc/vp/backup /etc/vp/backup/.ssh
sudo install -m 755 "$own" /usr/local/lib/vp/vp
sudo rm -rf /usr/local/lib/vp/dist && sudo install -d -m 755 /usr/local/lib/vp/dist
sudo install -m 644 $(awk -v d="$clients/" '{ print d $2 }' "$clients/SHA256SUMS") "$clients/SHA256SUMS" /usr/local/lib/vp/dist/
sudo install -m 755 "$proxy" /usr/local/lib/vp/iron-proxy
sudo install -m 644 "$repo/LICENSE" "$repo/THIRD_PARTY_NOTICES" /usr/local/lib/vp/
[[ ! -f $repo/install/update.sh ]] || sudo install -m 755 "$repo/install/update.sh" /usr/local/lib/vp/update.sh
sudo install -d -m 755 /etc/vp/update
printf '%s\n' ${kept[@]+"${kept[@]}"} | sudo tee /etc/vp/update/args >/dev/null
if [[ -n ${VP_UPDATE_PIN:-} && -n ${VP_UPDATE_SITE:-} ]]; then
  echo "$VP_UPDATE_PIN" | sudo tee /etc/vp/update/release.pub >/dev/null
  echo "$VP_UPDATE_SITE" | sudo tee /etc/vp/update/site >/dev/null
fi
if [[ -n ${VP_UPDATE_MANIFEST:-} ]]; then
  awk '$1 == "key" { k = $2 } $1 == "published" { p = $2 } END { print k, p }' "$VP_UPDATE_MANIFEST" | sudo tee /etc/vp/update/installed >/dev/null
elif [[ -n $dist ]]; then
  echo "$(awk '$1 == "key" { print $2 }' "$repo/install/broker-builds.sha256") 0" | sudo tee /etc/vp/update/installed >/dev/null
fi
sudo tee /usr/local/bin/vp >/dev/null <<'EOF'
#!/bin/sh
case "$1 ${2:-}" in "update on" | "update off" | "update now" | "update back" | "update check" | "update reminders") shift; exec sudo /usr/local/lib/vp/update.sh "$@" ;; esac
case "$1" in try) exec env VP_BROKER=@SCHEME@://@ADDR@ /usr/local/lib/vp/vp "$@" ;; esac
case "$1" in restart)
  case "$#:${2:-all}" in 1:all | 2:all) set -- vp-proxy vp ;; 2:proxy) set -- vp-proxy ;; 2:serve) set -- vp ;; *) echo "usage: vp restart [proxy|serve|all]" >&2; exit 2 ;; esac
  sudo systemctl restart "$@" || exit
  for _ in $(seq 30); do sleep 1; timeout 2 bash -c 'exec 3<>/dev/tcp/@BIND@/8080 && exec 4<>/dev/tcp/@BIND@/9094' 2>/dev/null && break; done
  exec /usr/local/bin/vp check ;;
esac
case "$1" in run | up | enroll | list) [ "$(id -un)" = vp ] || exec env VP_STATE=/var/lib/vp VP_BROKER=http://127.0.0.1:9094 VP_PROXY=http://127.0.0.1:8080 VP_CA=/etc/vp/ca.crt /usr/local/lib/vp/vp "$@" ;; esac
[ "$(id -un)" = vp ] || exec sudo sh -c 'set -a; . /etc/vp/broker.env; set +a; export HOME=/var/lib/vp; exec sudo --preserve-env=HOME,OP_SERVICE_ACCOUNT_TOKEN,VP_OP_VAULT,VP_OP,BWS_ACCESS_TOKEN,VP_BWS_PROJECT,BWS_SERVER_URL,VP_BWS,VAULT_ADDR,VAULT_TOKEN,VP_VAULT_MOUNT,VAULT_NAMESPACE,VAULT_CACERT,VP_AWS_SM_REGION,AWS_ACCESS_KEY_ID,AWS_SECRET_ACCESS_KEY,VP_AWS -u vp /usr/local/bin/vp "$@"' vp "$@"
export VP_STATE=/var/lib/vp VP_BASE=/etc/vp/iron-proxy.base.yaml VP_BROKER=@SCHEME@://@ADDR@
export VP_UI_URL=@UI_URL@
exec /usr/local/lib/vp/vp "$@"
EOF
sudo sed -i -e "s#@UI_URL@#$ui_url#" -e "s#@ADDR@#$ip:$env_port#" -e "s#@SCHEME@#$scheme#" -e "s#@BIND@#$bind#g" /usr/local/bin/vp
[[ $net == local ]] || sudo sed -i '/^case "\$1" in run | up | enroll | list)/d' /usr/local/bin/vp
sudo chmod 755 /usr/local/bin/vp
sed -e 's#"\.state/#"/var/lib/vp/#g' -e "s#^\( *tunnel_listen:\).*#\1 \"$bind:8080\"#" \
  "$repo/install/iron-proxy.base.yaml" | sudo tee /etc/vp/iron-proxy.base.yaml >/dev/null
grep -q "tunnel_listen: \"$bind:8080\"" /etc/vp/iron-proxy.base.yaml || { echo "could not set tunnel_listen in the template" >&2; exit 1; }
tmp=$(mktemp -d)
trap 'code=$?; rm -rf "$tmp"; [[ -z $dist ]] || rm -rf "$clients"; exit "$code"' EXIT
{
  sudo grep -v '^VP_ADDR=\|^VP_UI_ADDR=\|^VP_OWNER=\|^VP_UI_URL=\|^VP_BROKER=\|^VP_PROXY=\|^VP_TLS_\|^IRON_PROXY_TUNNEL_TLS_' /etc/vp/broker.env 2>/dev/null ||
    printf '%s\n' '# Read by vp-proxy.service, vp.service and vp-backup.service. For real 1Password, add:' \
      '#   OP_SERVICE_ACCOUNT_TOKEN=...   a service account with only the vault for vp (and write access, for vp connect)' \
      '#   VP_OP_VAULT=<that vault>       lists its fields in the catalog and `vp op list`' \
      '# For Bitwarden Secrets Manager too (install bws; install/README.md):' \
      '#   BWS_ACCESS_TOKEN=...           a machine account with only the project for vp (write access for vp connect --store bws)' \
      '#   VP_BWS_PROJECT=<its ID>        lists its secrets in the catalog and `vp store list bws`' \
      '# Vault or OpenBao: VAULT_ADDR=, VAULT_TOKEN=, VP_VAULT_MOUNT=<a KV version 2 mount> (VAULT_NAMESPACE=, VAULT_CACERT= if needed)' \
      '# AWS Secrets Manager: VP_AWS_SM_REGION=, and AWS_ACCESS_KEY_ID= with AWS_SECRET_ACCESS_KEY= unless an instance role is used' \
      '# install/broker.sh --store op|bws|vault|aws asks for any of these. After editing this file by hand: vp restart' \
      '# Backups run hourly and keep VP_BACKUP_KEEP=48. Where copies go (install/README.md), one of:' \
      '#   VP_BACKUP_TO=backup@nas:vp-backups      another machine over ssh, as key /etc/vp/backup/.ssh/id_ed25519.pub' \
      '#   VP_BACKUP_TO=s3://BUCKET/vp             with AWS_ACCESS_KEY_ID=, AWS_SECRET_ACCESS_KEY=, AWS_REGION=' \
      '#   VP_BACKUP_TO=https://HOST/BUCKET/vp     any S3-compatible store (R2, B2, MinIO), same keys'
  echo "VP_ADDR=$bind"
  echo "VP_UI_ADDR=$ui"
  [[ -z $owner ]] || echo "VP_OWNER=$owner"
  [[ -z $ui_url ]] || echo "VP_UI_URL=$ui_url"
  if [[ -n $notailnet ]]; then
    echo "VP_BROKER=https://$ip:$env_port" "VP_PROXY=https://$ip:$proxy_port" | tr ' ' '\n'
    echo "VP_TLS_CERT=/var/lib/vp/tls/server.crt" "VP_TLS_KEY=/var/lib/vp/tls/server.key" | tr ' ' '\n'
    echo "IRON_PROXY_TUNNEL_TLS_CERT=/var/lib/vp/tls/server.crt" "IRON_PROXY_TUNNEL_TLS_KEY=/var/lib/vp/tls/server.key" | tr ' ' '\n'
  fi
} | env_with_stores >"$tmp/broker.env"
sudo install -m 600 "$tmp/broker.env" /etc/vp/broker.env && rm -f "$tmp/broker.env"

as_vp() { sudo -u vp sh -c "umask 077; $1"; }
sudo test -f /var/lib/vp/ca/ca.key || as_vp "openssl genrsa -out /var/lib/vp/ca/ca.key 4096 2>/dev/null &&
  openssl req -x509 -new -nodes -key /var/lib/vp/ca/ca.key -sha256 -days 3650 -subj '/CN=vp CA ($(hostname))' \
    -addext 'basicConstraints=critical,CA:TRUE' -addext 'keyUsage=critical,keyCertSign' -out /var/lib/vp/ca/ca.crt"
if [[ -n $notailnet ]]; then
  sudo install -d -m 700 -o vp -g vp /var/lib/vp/tls
  sudo -u vp openssl x509 -in /var/lib/vp/tls/server.crt -noout -checkip "$ip" 2>/dev/null | grep -q 'does match' ||
    as_vp "openssl req -new -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -keyout /var/lib/vp/tls/server.key -subj '/CN=vp broker' -out /var/lib/vp/tls/server.csr 2>/dev/null &&
      printf 'subjectAltName=IP:$ip\nextendedKeyUsage=serverAuth\nbasicConstraints=critical,CA:FALSE\n' >/var/lib/vp/tls/ext &&
      openssl x509 -req -in /var/lib/vp/tls/server.csr -CA /var/lib/vp/ca/ca.crt -CAkey /var/lib/vp/ca/ca.key -CAcreateserial -CAserial /var/lib/vp/tls/serial \
        -days 825 -sha256 -extfile /var/lib/vp/tls/ext -out /var/lib/vp/tls/server.crt 2>/dev/null && rm -f /var/lib/vp/tls/server.csr /var/lib/vp/tls/ext"
fi
sudo test -f /var/lib/vp/mgmt-token || as_vp "openssl rand -hex 24 >/var/lib/vp/mgmt-token"
sudo test -f /etc/vp/backup/.ssh/id_ed25519 ||
  as_vp "ssh-keygen -q -t ed25519 -N '' -C 'vp-backup@$(hostname)' -f /etc/vp/backup/.ssh/id_ed25519"
printf '%s\n' 'Host *' '  BatchMode yes' '  IdentityFile /etc/vp/backup/.ssh/id_ed25519' \
  '  UserKnownHostsFile /etc/vp/backup/.ssh/known_hosts' '  StrictHostKeyChecking accept-new' '  ConnectTimeout 20' '  ServerAliveInterval 30' |
  sudo -u vp tee /etc/vp/backup/.ssh/config >/dev/null
if ! sudo test -f /var/lib/vp/backup.crt; then
  k=$(sudo -u vp mktemp -d)
  sudo -u vp env VP_STATE=/var/lib/vp /usr/local/lib/vp/vp backup init --key "$k/key" >/dev/null
  sudo install -m 400 -o root -g root "$k/key" /etc/vp/backup.key && sudo rm -rf "$k"
fi
sudo chmod 644 /var/lib/vp/ca/ca.crt
[[ $net != local ]] || sudo install -m 644 /var/lib/vp/ca/ca.crt /etc/vp/ca.crt

common='User=vp
Group=vp
EnvironmentFile=/etc/vp/broker.env
Environment=VP_STATE=/var/lib/vp VP_BASE=/etc/vp/iron-proxy.base.yaml VP_BACKUP_KEY=/etc/vp/backup.key VP_BROKER_ENV=/etc/vp/broker.env
WorkingDirectory=/var/lib/vp
Restart=always
RestartSec=3
NoNewPrivileges=yes
ProtectSystem=strict
ReadWritePaths=/var/lib/vp
ProtectHome=yes
PrivateTmp=yes
LimitCORE=0
UMask=0077
CapabilityBoundingSet=
PrivateDevices=yes
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectKernelLogs=yes
ProtectControlGroups=yes
ProtectClock=yes
ProtectHostname=yes
RestrictNamespaces=yes
RestrictSUIDSGID=yes
RestrictRealtime=yes
LockPersonality=yes
SystemCallArchitectures=native
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX AF_NETLINK'
sudo tee /etc/systemd/system/vp-proxy.service >/dev/null <<EOF
[Unit]
Description=vp: iron-proxy, the credential-swapping proxy
After=network-online.target tailscaled.service
Wants=network-online.target
StartLimitIntervalSec=0

[Service]
$common
ExecStartPre=/usr/bin/env VP_NO_RELOAD=1 /usr/local/lib/vp/vp apply
ExecStart=/bin/sh -c 'IRON_MANAGEMENT_API_KEY=\$\$(cat /var/lib/vp/mgmt-token) /usr/local/lib/vp/vp supervise proxy -- /usr/local/lib/vp/iron-proxy -config /var/lib/vp/iron-proxy.yaml 2>&1 | /usr/local/lib/vp/vp log /var/lib/vp/audit.log >/dev/null'

[Install]
WantedBy=multi-user.target
EOF
sudo tee /etc/systemd/system/vp.service >/dev/null <<EOF
[Unit]
Description=vp: vp serve (expiry, vp run, machine installer, catalog, owner page)
After=network-online.target tailscaled.service vp-proxy.service
Wants=network-online.target vp-proxy.service
StartLimitIntervalSec=0

[Service]
$common
ExecStart=/bin/sh -c '/usr/local/lib/vp/vp supervise broker -- /usr/local/lib/vp/vp serve --listen \$\${VP_ADDR}:9094 --ui \$\${VP_UI_ADDR}:9095 2>&1 | /usr/local/lib/vp/vp log /var/lib/vp/vp.log >/dev/null'

[Install]
WantedBy=multi-user.target
EOF
sudo tee /etc/systemd/system/vp-backup.service >/dev/null <<EOF
[Unit]
Description=vp: vp backup run (encrypted backup, retention, offsite copy)
After=network-online.target tailscaled.service
Wants=network-online.target

[Service]
Type=oneshot
User=vp
Group=vp
EnvironmentFile=/etc/vp/broker.env
Environment=VP_STATE=/var/lib/vp VP_BASE=/etc/vp/iron-proxy.base.yaml VP_BACKUP_DIR=/var/lib/vp-backups HOME=/etc/vp/backup
WorkingDirectory=/var/lib/vp
ExecStart=/bin/sh -c 'exec /usr/local/lib/vp/vp backup run >>/var/lib/vp/vp.log 2>&1'
TimeoutStartSec=30min
UMask=0077
LimitCORE=0
NoNewPrivileges=yes
ProtectSystem=strict
ReadWritePaths=/var/lib/vp /var/lib/vp-backups /etc/vp/backup
ProtectHome=yes
PrivateTmp=yes
EOF
sudo tee /etc/systemd/system/vp-update.service >/dev/null <<EOF
[Unit]
Description=vp: daily version check, and the update itself after vp update on
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/local/lib/vp/update.sh tick
TimeoutStartSec=30min
EOF
sudo tee /etc/systemd/system/vp-update.timer >/dev/null <<EOF
[Unit]
Description=vp: daily version check

[Timer]
OnCalendar=daily
RandomizedDelaySec=24h
Persistent=true

[Install]
WantedBy=timers.target
EOF
sudo tee /etc/systemd/system/vp-backup.timer >/dev/null <<EOF
[Unit]
Description=vp: hourly backup

[Timer]
OnCalendar=hourly
RandomizedDelaySec=5min
Persistent=true

[Install]
WantedBy=timers.target
EOF
if [[ -f /etc/systemd/system/vp-backup.path ]]; then
  sudo systemctl disable --now --quiet vp-backup.path
  sudo rm -f /etc/systemd/system/vp-backup.path
fi
sudo systemctl daemon-reload
sudo systemctl enable --quiet vp-proxy.service vp.service vp-backup.timer vp-update.timer
sudo systemctl restart vp-proxy.service vp.service vp-backup.timer
sudo systemctl start vp-update.timer
sudo systemctl start --no-block vp-backup.service
[[ -n ${VP_UPDATING:-} ]] || sudo systemctl start --no-block vp-update.service

for _ in $(seq 30); do
  timeout 2 bash -c "exec 3<>/dev/tcp/$bind/8080" 2>/dev/null && timeout 2 bash -c "exec 3<>/dev/tcp/$bind/9094" 2>/dev/null && break
  sleep 1
done
systemctl is-active --quiet vp-proxy.service vp.service && timeout 2 bash -c "exec 3<>/dev/tcp/$bind/9094" 2>/dev/null ||
  { echo "the services did not come up:" >&2; sudo tail -5 /var/lib/vp/audit.log /var/lib/vp/vp.log >&2; exit 1; }
if [[ $bind != "$ip" ]] && ! timeout 5 bash -c "exec 3<>/dev/tcp/$ip/$env_port" 2>/dev/null; then
  echo "warning: the broker listens on $bind, but $ip:$env_port doesn't answer from here. That is expected where the NAT doesn't loop back. If a machine's install line can't connect, forward TCP $env_port and $proxy_port on $ip to 9094 and 8080 on $bind, or run this line again with --public-port PORT --public-proxy-port PORT: the ports that do reach them." >&2
  warnings+=(ports-unchecked)
fi
if [[ -n $paste_key ]]; then
  if [[ -n $tty ]] && /usr/local/bin/vp secret paste "$paste_key" </dev/tty; then :; else
    echo "the key for $paste_key is not saved yet: run vp secret paste $paste_key" >&2
    warnings+=(key-not-saved)
  fi
fi

cat <<EOF

The broker is running (vp-proxy.service, vp.service): proxy $scheme://$ip:$proxy_port, machines $scheme://$ip:$env_port.$([[ -z $notailnet ]] || echo "
No tailnet: both take TLS only, and machines are identified by their token alone. Add one with: vp machine add NAME any")
Proxy CA sha256: $(sudo sha256sum /var/lib/vp/ca/ca.crt | cut -d' ' -f1)
Machine client builds served to machines ($built):
$(sed 's/^/  /' /usr/local/lib/vp/dist/SHA256SUMS)
$(if [[ -n $url && -n $owner ]]; then
  echo "Owner page: $url   (from your other devices you are signed in as $owner through the tailnet;"
  echo "  on the broker itself, sign in with the owner token: sudo cat /var/lib/vp/ui-token)"
elif [[ -n $url ]]; then
  echo "Owner page: $url#token=\$(sudo cat /var/lib/vp/ui-token)"
  echo "  To sign in with your tailnet login instead, re-run with --owner <you@github> (this broker is tagged)."
else
  echo "Owner page: http://$ui:9095/#token=\$(sudo cat /var/lib/vp/ui-token)$([[ $ui == 127.0.0.1 ]] && echo "   (loopback: $ip is not a tailnet address)")"
fi)
$(stores_summary 'https://developer.1password.com/docs/cli/get-started/')   (settings in /etc/vp/broker.env)

Backups: on, hourly, into /var/lib/vp-backups. Nothing to do now; once vp works, the owner page shows how to keep the backup key and copies off this computer.
$(if ! sudo test -s /etc/vp/update/site; then
  echo "Updates: run the install line again. This install has no pinned release key, so automatic updates aren't available."
elif [[ $(sudo cat /etc/vp/update/auto 2>/dev/null) == on ]]; then
  echo "Automatic updates: on. Once a day it installs a newer signed release and rolls back by itself if a check fails (vp update off)."
else
  echo "Automatic updates: off. Turn them on with: vp update on   (either way, vp version and the owner page say when a release is out)"
fi)

Licence: Apache-2.0, /usr/local/lib/vp/LICENSE. Third-party licences: /usr/local/lib/vp/THIRD_PARTY_NOTICES.

Next: the setup page walks you through the rest: $(if [[ -n $url ]]; then echo "${url}setup"; else echo "http://$ui:9095/setup#token=\$(sudo cat /var/lib/vp/ui-token)"; fi)
Or in the terminal:
$([[ -n $paste_key ]] && vp_has_secret "$paste_key" || echo "  vp secret paste anthropic        paste a key (or: vp secret add NAME op://<vault>/<item>/<field>)")
$(case $net in
  tailnet) echo "  vp machine add laptop <its tailnet IP>   prints a one-time line to run on that machine (or: vp machine import)" ;;
  local) echo "  vp machine add laptop 127.0.0.1, then on this computer: vp enroll <the vpe_ code it prints>   (not its curl line: on the broker that replaces vp)" ;;
  *) echo "  vp machine add laptop any      prints a one-time line to run on that machine" ;;
esac)
  Then: vp grant anthropic --machine laptop --provider anthropic
EOF
echo "vp-setup: ok network=$net broker=$scheme://$ip:$env_port warnings=$(IFS=,; echo "${warnings[*]:-none}")"
