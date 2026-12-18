#!/bin/bash
set -euo pipefail
repo=$(cd "$(dirname "$0")/.." && pwd)
ip= owner= ui_url= dist= ask_token= op_vault= store= awake= open=1 uninstall= purge= notailnet= bind= kept=() network=auto backup_key= yes= net= warnings=()
while [[ $# -gt 0 ]]; do
  case $1 in
  --ip) ip=${2:?--ip needs an address}; kept+=("$1" "$2"); shift 2 ;;
  --owner) owner=${2:?--owner needs a tailnet login, such as you@github}; kept+=("$1" "$2"); shift 2 ;;
  --ui-url) ui_url=${2:?--ui-url needs a URL}; kept+=("$1" "$2"); shift 2 ;;
  --dist) dist=$(cd "${2:?--dist needs a directory}" && pwd); shift 2 ;;
  --op-token) ask_token=1; shift ;;
  --op-vault) op_vault=${2:?--op-vault needs a vault name}; shift 2 ;;
  --store) store=${2:?--store needs op, bws, vault or aws}; shift 2 ;;
  --stay-awake) awake=on; shift ;;
  --allow-sleep) awake=off; shift ;;
  --no-open) open=; shift ;;
  --no-tailnet) notailnet=1; kept+=("$1"); shift ;;
  --bind) bind=${2:?--bind needs an address of this Mac}; kept+=("$1" "$2"); shift 2 ;;
  --network) network=${2:?--network needs auto, tailnet, public, private or local}; kept+=("$1" "$2"); shift 2 ;;
  --yes) yes=1; open=; shift ;;
  --uninstall) uninstall=1; shift ;;
  --purge) purge=1; shift ;;
  *)
    cat >&2 <<'EOF'
or, without a clone (install/get.sh):
  curl -fsSL https://vp.gregthegreek.com/install | sh

  [--network auto|tailnet|public|private|local] [--ip ADDR] [--no-tailnet [--bind ADDR]] [--owner LOGIN] [--ui-url URL]
                     as on Linux (install/broker.sh)
  [--yes]            ask nothing but secrets; don't open the owner page
  [--op-token]       ask for the 1Password service account token again
  [--op-vault NAME]  the vault vp reads (VP_OP_VAULT)
  [--store op|bws|vault|aws]   ask for that password manager's settings (a fresh install offers a choice)
  [--stay-awake | --allow-sleep]   keep the Mac from sleeping while on power (kept across re-runs)
  [--dist DIR]       the binaries from DIR instead of the GitHub release
  [--no-open]        don't open the owner page
  --uninstall [--purge]   remove it (--purge: state and backups too)
EOF
    exit 2
    ;;
  esac
done
[[ $(uname -s) == Darwin ]] || { echo "this is the macOS installer; on Linux run install/broker.sh" >&2; exit 1; }
pkg=
[[ ${VP_INSTALLER:-} != pkg ]] || pkg=1 yes=1 open=
[[ $(id -u) != 0 || -n ${VP_UPDATING:-}$pkg ]] || { echo "run it as yourself (an admin), not as root: it asks for sudo" >&2; exit 1; }
umask 022
[[ -z $purge || -n $uninstall ]] || { echo "--purge goes with --uninstall" >&2; exit 2; }
cd /
sudo -v -p "Password for $(id -un) (to install the broker's services): "
labels="vp.proxy vp.serve vp.backup vp.awake"
if git -C "$repo" rev-parse --git-dir >/dev/null 2>&1; then again=$repo/install/broker.sh
elif [[ -n ${VP_AGAIN:-} ]]; then again=$VP_AGAIN
else again="curl -fsSL https://vp.gregthegreek.com/install | sh -s --"; fi
plist() { echo "/Library/LaunchDaemons/$1.plist"; }
fw=/usr/libexec/ApplicationFirewall/socketfilterfw
listeners="/usr/local/lib/vp/vp /usr/local/lib/vp/iron-proxy"

ts=
for c in "$(command -v tailscale 2>/dev/null || true)" /opt/homebrew/bin/tailscale /usr/local/bin/tailscale \
  /Applications/Tailscale.app/Contents/MacOS/Tailscale; do
  if [[ -n $c && -x $c ]]; then ts=$c; break; fi
done
tsc() { "$ts" "$@" 2>/dev/null || sudo "$ts" "$@"; }
json() { osascript -l JavaScript -e "function run(a) { var s = JSON.parse(\$.NSString.stringWithContentsOfFileEncodingError(a[0], 4, null).js); return String($2) }" "$1" 2>/dev/null; }
served443() {
  tsc serve status --json >"$tmp/serve.json" 2>/dev/null || return 0
  json "$tmp/serve.json" "((((s || {}).Web || {})['$1:443'] || {}).Handlers || {})['/'] ? s.Web['$1:443'].Handlers['/'].Proxy || '' : ''"
}
tmp=$(mktemp -d)
trap 'code=$?; rm -rf "$tmp"; exit "$code"' EXIT

if [[ -n $uninstall ]]; then
  for l in $labels vp.update; do
    sudo launchctl bootout "system/$l" 2>/dev/null || true
    sudo rm -f "$(plist "$l")"
  done
  if [[ -n $ts ]] && tsc status --json >"$tmp/st.json"; then
    dns=$(json "$tmp/st.json" "((s.Self || {}).DNSName || '').replace(/\.$/, '')")
    if [[ -n $dns && $(served443 "$dns") == http://127.0.0.1:9095 ]]; then
      tsc serve --https=443 off >/dev/null && echo "removed tailscale serve https://$dns/"
    fi
  fi
  grep -q 'install/br[a-z]*-macos.sh' /usr/local/bin/vp 2>/dev/null && sudo rm -f /usr/local/bin/vp
  if [[ -x $fw ]]; then for b in $listeners; do sudo "$fw" --remove "$b" >/dev/null 2>&1 || true; done; fi
  sudo rm -f /etc/sudoers.d/vp
  sudo rm -rf /usr/local/lib/vp /var/log/vp-launch.log /var/lib/vp-update
  if [[ -n $purge ]]; then
    sudo rm -rf /var/lib/vp /var/lib/vp-backups /etc/vp
    sudo dscl . -delete /Users/_vp 2>/dev/null || true
    sudo dscl . -delete /Groups/_vp 2>/dev/null || true
    echo "The broker is removed, with its state, backups and the _vp user."
  else
    echo "The broker is removed: its services, binaries and /usr/local/bin/vp."
    echo "Kept, so a re-install picks up where it left off: /var/lib/vp (grants, machines, CA,"
    echo "tokens), /etc/vp (settings, 1Password token, backup key), /var/lib/vp-backups and the _vp user."
    echo "To erase them too: $again --uninstall --purge"
  fi
  exit 0
fi

tty=
{ : </dev/tty; } 2>/dev/null && tty=1
warn_hard() {
  local line
  { printf '\n%s\n' '!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!'
    for line in "$@"; do printf '!!  %s\n' "$line"; done
    printf '%s\n\n' '!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!'; } >&2
}
ipv4() { [[ $1 =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; }
detect_network() {
  local tsip why route pub n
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
  tsip=
  [[ -z $ts ]] || tsip=$(tsc ip -4 | head -1 || true)
  [[ -n $tsip ]] || tsip=$(ifconfig 2>/dev/null | awk '/^utun/ { u = 1 } /^[a-z]/ && !/^utun/ { u = 0 }
    u && $1 == "inet" { split($2, o, "."); if (o[1] == 100 && o[2] >= 64 && o[2] < 128) { print $2; exit } }')
  if [[ -n $tsip && $network != public && $network != private ]]; then
    ip=$tsip net=tailnet
    return
  fi
  if [[ -n $pkg && $network == auto ]]; then
    ip=127.0.0.1 net=local network=local
    kept+=(--network local)
    return
  fi
  if [[ -z $ts ]]; then why="Tailscale isn't installed on this Mac"
  elif [[ -z $tsip ]]; then why="Tailscale is installed here but not connected (open Tailscale and connect)"
  else why="you chose --network $network"; fi
  [[ $network != tailnet ]] || { echo "--network tailnet: no tailnet address: $why. Connect to Tailscale and run the line again." >&2; exit 1; }
  route=$(ipconfig getifaddr "$(route -n get default 2>/dev/null | awk '/interface:/ { print $2 }')" 2>/dev/null || true)
  pub=$(curl -fsS --max-time 5 https://api.ipify.org 2>/dev/null || true)
  ipv4 "$pub" || pub=
  if [[ $network == auto && -n $pub && -n $route && $pub != "$route" && -n $tty && -z $yes ]]; then
    printf '%s\n' "No tailnet: $why. Where are the machines that will use this broker?" \
      "  1) Anywhere on the internet: this Mac's traffic leaves from $pub (TLS, a token per machine)" \
      "  2) On this Mac's own network: they reach it at $route" \
      "  Or type the public address machines reach it at, if it isn't $pub (behind a router, forward TCP 8080 and 9094 to this Mac)" >/dev/tty
    IFS= read -r -p 'Choice (Enter: 1): ' n </dev/tty || true
    if ipv4 "$n"; then pub=$n network=public; elif [[ $n == 2 ]]; then network=private; else network=public; fi
  fi
  if [[ $network == private || -z $pub ]]; then
    [[ $network != public ]] || { echo "--network public: could not find this Mac's public address; pass --ip ADDR" >&2; exit 1; }
    [[ -n $route ]] || { echo "no tailnet and no network address here: $why. Pass --ip ADDR" >&2; exit 1; }
    ip=$route net=private
    warn_hard "WARNING: NO TAILNET. $why." \
      "Machines must reach this broker at $ip on this Mac's own network, without a tailnet." \
      "That works for machines on the same network only, and its traffic there is plain HTTP." \
      "To use Tailscale instead: install it, connect, and run this line again."
  else
    ip=$pub net=public notailnet=1
    warn_hard "WARNING: NO TAILNET. $why." \
      "Machines will reach this broker over the internet at $ip, on ports 8080 and 9094." \
      "Both take TLS only and every machine needs its own token, but anyone can see they're there." \
      "To use Tailscale instead: install it, connect, and run this line again."
  fi
  warnings+=(no-tailnet)
}
detect_network
[[ $ip =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "--ip: $ip is not an IPv4 address" >&2; exit 1; }
IFS=. read -r o1 o2 _ <<<"$ip"
public=1
((o1 == 10 || o1 == 127 || (o1 == 172 && o2 >= 16 && o2 < 32) || (o1 == 192 && o2 == 168) || (o1 == 169 && o2 == 254) || (o1 == 100 && o2 >= 64 && o2 < 128))) && public=
[[ -z $public || -n $notailnet ]] || { echo "--ip $ip is a public address: machines would reach the broker over the internet. Use a tailnet or private address, or --no-tailnet (TLS and token-only machines)" >&2; exit 1; }
scheme=http
[[ -z $notailnet ]] || scheme=https
[[ -z $bind || -n $notailnet ]] || { echo "--bind needs --no-tailnet" >&2; exit 1; }
local_addr() { ifconfig 2>/dev/null | awk '$1 == "inet" { print $2 }' | grep -qxF "$1"; }
[[ -z $bind ]] || local_addr "$bind" || { echo "--bind $bind is not an address of this Mac" >&2; exit 1; }
if [[ -z $bind ]] && { [[ -z $notailnet ]] || local_addr "$ip"; }; then
  bind=$ip
elif [[ -z $bind ]]; then
  bind=$(ipconfig getifaddr "$(route -n get default 2>/dev/null | awk '/interface:/ { print $2 }')" 2>/dev/null || true)
  [[ -n $bind ]] || { echo "--ip $ip is not an address of this Mac, and it has no default route to listen on instead" >&2; exit 1; }
  echo "--ip $ip is not an address of this Mac (NAT): listening on $bind, the address its default route uses. Forward TCP 8080 and 9094 from $ip to it, or name another with --bind ADDR." >&2
fi
if ((o1 == 100 && o2 >= 64 && o2 < 128)); then ui=$ip; else ui=127.0.0.1; fi
dns= login=
if [[ $net != local && -n $ts ]] && tsc status --json >"$tmp/st.json"; then
  dns=$(json "$tmp/st.json" "((s.Self || {}).DNSName || '').replace(/\.$/, '')")
  login=$(json "$tmp/st.json" "(s.Self || {}).Tags || !s.Self ? '' : ((s.User || {})[String(s.Self.UserID)] || {}).LoginName || ''")
fi
env_get() { sudo sed -n "s/^$1=//p" /etc/vp/broker.env 2>/dev/null | tail -1 | tr -d "'\"" || true; }
[[ -n $owner || $net == local ]] || owner=$(env_get VP_OWNER)
[[ -n $owner ]] || owner=$login
[[ -z $ui_url || $ui_url =~ ^https?://[A-Za-z0-9.:-]+/?$ ]] || { echo "--ui-url: $ui_url is not http(s)://HOST[:PORT]" >&2; exit 1; }
[[ -n $awake ]] || { [[ -f $(plist vp.awake) ]] && awake=on || awake=off; }

if [[ $(sysctl -n hw.optional.arm64 2>/dev/null) == 1 ]]; then arch=arm64; else arch=x86_64; fi
sums=$repo/install/broker-builds.sha256
[[ -n $dist ]] || { echo "a Mac doesn't build vp from a checkout: install the newest release (curl -fsSL https://vp.gregthegreek.com/install | sh), or pass --dist DIR with builds from install/release.sh on Linux" >&2; exit 1; }
want=$(awk '$1 == "key" { print $2 }' "$sums" 2>/dev/null)
[[ -n $want ]] || { echo "$sums is missing: install/release.sh writes it next to the builds" >&2; exit 1; }
for f in vp-linux-x86_64 vp-linux-aarch64 vp-darwin-arm64 vp-darwin-x86_64 "vp-broker-darwin-$arch" "iron-proxy-darwin-$arch"; do
  w=$(awk -v f="$f" '$2 == f { print $1 }' "$sums")
  [[ -f $dist/$f ]] || { echo "$dist has no $f" >&2; exit 1; }
  got=$(shasum -a 256 "$dist/$f" | cut -d' ' -f1)
  [[ -n $w && $got == "$w" ]] || { echo "$f has sha256 $got, but $sums lists ${w:-nothing}; not installing it" >&2; exit 1; }
done

envkeys=() envvals=()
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
    need_cli VP_OP op 1Password "brew install 1password-cli"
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
    need_cli VP_AWS aws "AWS Secrets Manager" "brew install awscli"
    ask VP_AWS_SM_REGION "AWS Secrets Manager region (VP_AWS_SM_REGION), such as us-east-1"
    ask AWS_ACCESS_KEY_ID "AWS access key ID (Enter to use an instance role or profile instead)"
    ! env_has AWS_ACCESS_KEY_ID || ask AWS_SECRET_ACCESS_KEY "AWS secret access key" hidden ;;
  *) echo "--store: one of op (1Password), bws (Bitwarden Secrets Manager), vault (Vault or OpenBao), aws (AWS Secrets Manager)" >&2; exit 2 ;;
  esac
}
pick_store() {
  local n
  printf '%s\n' 'Which password manager holds the keys vp should hand out?' '  1) 1Password' \
    '  2) Bitwarden Secrets Manager' '  3) HashiCorp Vault or OpenBao' '  4) AWS Secrets Manager' \
    "  Enter) later, in the setup page this opens in your browser" >/dev/tty
  IFS= read -r -p 'Choice: ' n </dev/tty || true
  case $n in 1) store=op ;; 2) store=bws ;; 3) store=vault ;; 4) store=aws ;; *) store= ;; esac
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
[[ -z ${OP_SERVICE_ACCOUNT_TOKEN:-}$ask_token$op_vault ]] || store=${store:-op}
[[ -z $op_vault ]] || env_set VP_OP_VAULT "$op_vault"
[[ -n $store || -z $tty ]] || sudo test -f /etc/vp/broker.env || pick_store
[[ -z $store ]] || ask_store "$store"

url=
if [[ -n $dns && $ui == "$ip" ]]; then
  served=$(served443 "$dns")
  if [[ -n $served && $served != http://127.0.0.1:9095 ]]; then
    echo "tailscale serve already sends https://$dns/ to $served; the owner page stays on $ip:9095 with its token" >&2
  elif echo "setting up tailscale serve: https://$dns/ -> the owner page" && tsc serve --bg --yes --https=443 http://127.0.0.1:9095 >/dev/null; then
    ui=127.0.0.1 url=https://$dns/
  else
    echo "tailscale serve failed (HTTPS certificates off on the tailnet?); the owner page stays on $ip:9095 with its token" >&2
  fi
fi
[[ -n $ui_url ]] || ui_url=${url%/}
[[ -n $ui_url || $ui == 127.0.0.1 ]] || ui_url=http://$ui:9095

if ! dscl . -read /Users/_vp >/dev/null 2>&1; then
  id=$( (dscl . -list /Users UniqueID; dscl . -list /Groups PrimaryGroupID) | awk '{ used[$2] = 1 }
    END { for (i = 450; i > 300; i--) if (!used[i]) { print i; exit } }')
  sudo dscl . -create /Groups/_vp PrimaryGroupID "$id"
  sudo dscl . -create /Groups/_vp Password '*'
  sudo dscl . -append /Groups/_vp RecordName vp
  sudo dscl . -create /Users/_vp UniqueID "$id"
  sudo dscl . -create /Users/_vp PrimaryGroupID "$id"
  sudo dscl . -create /Users/_vp UserShell /usr/bin/false
  sudo dscl . -create /Users/_vp NFSHomeDirectory /var/lib/vp
  sudo dscl . -create /Users/_vp Password '*'
  sudo dscl . -create /Users/_vp IsHidden 1
  sudo dscl . -append /Users/_vp RecordName vp
fi
sudo dscl . -create /Users/_vp RealName 'vp broker'

for l in $labels; do sudo launchctl bootout "system/$l" 2>/dev/null || true; done
sudo install -d -m 755 /usr/local/bin /usr/local/lib /usr/local/lib/vp /etc/vp /var/lib
sudo install -d -m 700 -o _vp -g _vp /var/lib/vp /var/lib/vp/ca /var/lib/vp-backups /etc/vp/backup /etc/vp/backup/.ssh
sudo install -m 755 "$dist/vp-broker-darwin-$arch" /usr/local/lib/vp/vp
sudo install -m 755 "$dist/iron-proxy-darwin-$arch" /usr/local/lib/vp/iron-proxy
sudo install -m 755 "$repo/install/broker-macos.sh" /usr/local/lib/vp/broker-macos.sh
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
else
  echo "$want 0" | sudo tee /etc/vp/update/installed >/dev/null
fi
sudo xattr -c /usr/local/lib/vp/vp /usr/local/lib/vp/iron-proxy
adhoc_as() { codesign -dv "$2" 2>&1 | grep -x 'Signature=adhoc' >/dev/null || return 0; sudo codesign -f -s - -i "$1" "$2" >/dev/null 2>&1 || true; }
adhoc_as com.gregthegreek.vp.broker /usr/local/lib/vp/vp
adhoc_as com.gregthegreek.vp.iron-proxy /usr/local/lib/vp/iron-proxy
fw_allowed() { sudo "$fw" --listapps 2>/dev/null | awk -v b="$1" 'f == 1 { print } { f = $NF == b ? 1 : 0 }' | grep 'Allow incoming' >/dev/null; }
if [[ $net != local && -x $fw ]]; then
  for b in $listeners; do
    sudo "$fw" --remove "$b" >/dev/null 2>&1 || true
    sudo "$fw" --add "$b" >/dev/null 2>&1 || true
    sudo "$fw" --unblockapp "$b" >/dev/null 2>&1 || true
    fw_allowed "$b" || { warn_hard "WARNING: the macOS application firewall did not take vp's rule for $b." \
      "With the firewall on, machines connect to ports 8080 and 9094 but never get an answer. Allow it with:" \
      "  sudo $fw --add $b" "  sudo $fw --unblockapp $b"; warnings+=(firewall); }
  done
  if [[ $("$fw" --getglobalstate 2>/dev/null) == *"is enabled"* && $("$fw" --getblockall 2>/dev/null) == *"blocking all"* ]]; then
    warn_hard "WARNING: the macOS firewall blocks all incoming connections (System Settings > Network > Firewall > Options)." \
      "Machines can't reach this broker until you turn off \"Block all incoming connections\"."
    warnings+=(firewall-block-all)
  fi
fi
sudo rm -rf /usr/local/lib/vp/dist && sudo install -d -m 755 /usr/local/lib/vp/dist
sudo install -m 644 "$dist"/vp-linux-x86_64 "$dist"/vp-linux-aarch64 "$dist"/vp-darwin-arm64 "$dist"/vp-darwin-x86_64 /usr/local/lib/vp/dist/
(cd /usr/local/lib/vp/dist && shasum -a 256 vp-darwin-arm64 vp-darwin-x86_64 vp-linux-aarch64 vp-linux-x86_64) | sudo tee /usr/local/lib/vp/dist/SHA256SUMS >/dev/null
sudo tee /usr/local/bin/vp >/dev/null <<EOF
#!/bin/sh
uninstall_marker=install/broker-macos.sh
case "\$1 \${2:-}" in "update " | "update on" | "update off" | "update now" | "update back" | "update check" | "update reminders") shift; exec sudo /usr/local/lib/vp/update.sh "\$@" ;; esac
case "\${1:-}" in help | --help | -h) exec /usr/local/lib/vp/vp help \${2:+"\$2"} ;; esac
for a; do case \$a in --) break ;; --help | -h) exec /usr/local/lib/vp/vp help "\$1" ;; esac; done
has_src() {
  shift 2; prev=
  for a; do
    case \$prev in --tag | --name) ;; *) case \$a in - | [!-]*) return 0 ;; esac ;; esac
    prev=\$a
  done
  return 1
}
case "\$1" in try) exec env VP_BROKER=$scheme://$ip:9094 /usr/local/lib/vp/vp "\$@" ;; esac
case "\$1" in restart)
  case "\$#:\${2:-all}" in 1:all | 2:all) set -- vp.proxy vp.serve ;; 2:proxy) set -- vp.proxy ;; 2:serve) set -- vp.serve ;; *) echo "usage: vp restart [proxy|serve|all]" >&2; exit 2 ;; esac
  for l; do sudo launchctl kickstart -k "system/\$l" || exit; done
  for _ in \$(seq 30); do sleep 1; nc -z -G 2 $bind 8080 2>/dev/null && nc -z -G 2 $bind 9094 2>/dev/null && break; done
  exec /usr/local/bin/vp check ;;
esac
$([[ $net == local ]] && echo 'case "$1" in run | up | enroll | list) [ "$(id -un)" = _vp ] || exec env VP_STATE=/var/lib/vp VP_BROKER=http://127.0.0.1:9094 VP_PROXY=http://127.0.0.1:8080 VP_CA=/etc/vp/ca.crt /usr/local/lib/vp/vp "$@" ;; esac')
if [ "\$(id -un)" != _vp ]; then
  if [ "\$1 \$2" = "machine import" ] && [ -n "$ts" ] && ! has_src "\$@"; then
    st=\$("$ts" status --json) || exit 1
    printf '%s\n' "\$st" | (cd / && sudo -u _vp /usr/local/bin/vp "\$@" -)
    exit
  fi
  exec sudo /usr/local/lib/vp/launch cli "\$@"
fi
export VP_STATE=/var/lib/vp VP_BASE=/etc/vp/iron-proxy.base.yaml VP_BROKER=$scheme://$ip:9094 VP_TAILSCALE="$ts"
export VP_UI_URL=$ui_url
cd /var/lib/vp && exec /usr/local/lib/vp/vp "\$@"
EOF
sudo chmod 755 /usr/local/bin/vp
sed -e 's#"\.state/#"/var/lib/vp/#g' -e "s#^\( *tunnel_listen:\).*#\1 \"$bind:8080\"#" \
  "$repo/install/iron-proxy.base.yaml" | sudo tee /etc/vp/iron-proxy.base.yaml >/dev/null
grep -q "tunnel_listen: \"$bind:8080\"" /etc/vp/iron-proxy.base.yaml || { echo "could not set tunnel_listen in the template" >&2; exit 1; }
{
  sudo grep -v '^VP_ADDR=\|^VP_UI_ADDR=\|^VP_OWNER=\|^VP_UI_URL=\|^VP_TAILSCALE=\|^VP_BROKER=\|^VP_TLS_\|^IRON_PROXY_TUNNEL_TLS_' /etc/vp/broker.env 2>/dev/null ||
    printf '%s\n' '# Read (as sh) by the broker'"'"'s launchd services, as root: keep it 0600 root.' \
      '# 1Password: OP_SERVICE_ACCOUNT_TOKEN (install/broker.sh --op-token sets it) and VP_OP_VAULT.' \
      '# Bitwarden Secrets Manager: BWS_ACCESS_TOKEN (a machine account) and VP_BWS_PROJECT (its project ID); install bws (install/README.md).' \
      '# Vault or OpenBao: VAULT_ADDR, VAULT_TOKEN and VP_VAULT_MOUNT (a KV version 2 mount); VAULT_NAMESPACE and VAULT_CACERT if needed.' \
      '# AWS Secrets Manager: VP_AWS_SM_REGION, and AWS_ACCESS_KEY_ID with AWS_SECRET_ACCESS_KEY unless an instance role or profile is used.' \
      '# install/broker.sh --store op|bws|vault|aws asks for any of these. After editing this file by hand: vp restart' \
      '# Backups run hourly and keep VP_BACKUP_KEEP=48. Where copies go (install/README.md), one of:' \
      '#   VP_BACKUP_TO=backup@nas:vp-backups      another machine over ssh, as key /etc/vp/backup/.ssh/id_ed25519.pub' \
      '#   VP_BACKUP_TO=s3://BUCKET/vp             with AWS_ACCESS_KEY_ID=, AWS_SECRET_ACCESS_KEY=, AWS_REGION=' \
      '#   VP_BACKUP_TO=https://HOST/BUCKET/vp     any S3-compatible store (R2, B2, MinIO), same keys'
  echo "VP_ADDR=$bind"
  echo "VP_UI_ADDR=$ui"
  [[ -z $owner ]] || echo "VP_OWNER=$owner"
  [[ -z $ui_url ]] || echo "VP_UI_URL=$ui_url"
  [[ -z $ts ]] || echo "VP_TAILSCALE='$ts'"
  if [[ -n $notailnet ]]; then
    echo "VP_BROKER=https://$ip:9094"
    echo "VP_TLS_CERT=/var/lib/vp/tls/server.crt" "VP_TLS_KEY=/var/lib/vp/tls/server.key" | tr ' ' '\n'
    echo "IRON_PROXY_TUNNEL_TLS_CERT=/var/lib/vp/tls/server.crt" "IRON_PROXY_TUNNEL_TLS_KEY=/var/lib/vp/tls/server.key" | tr ' ' '\n'
  fi
} | env_with_stores >"$tmp/broker.env"
sudo install -m 600 -o root -g wheel "$tmp/broker.env" /etc/vp/broker.env
rm -f "$tmp/broker.env"
sudo tmutil addexclusion /etc/vp/broker.env /var/lib/vp 2>/dev/null || true

as_vp() { sudo -u _vp sh -c "umask 077; cd /var/lib/vp && $1"; }
sudo test -f /var/lib/vp/ca/ca.key || as_vp "/usr/bin/openssl genrsa -out /var/lib/vp/ca/ca.key 4096 2>/dev/null &&
  /usr/bin/openssl req -x509 -new -nodes -key /var/lib/vp/ca/ca.key -sha256 -days 3650 -subj '/CN=vp CA ($(hostname -s))' \
    -addext 'basicConstraints=critical,CA:TRUE' -addext 'keyUsage=critical,keyCertSign' -out /var/lib/vp/ca/ca.crt"
if [[ -n $notailnet ]]; then
  sudo install -d -m 700 -o _vp -g _vp /var/lib/vp/tls
  sudo -u _vp /usr/bin/openssl x509 -in /var/lib/vp/tls/server.crt -noout -text 2>/dev/null | grep -qx " *IP Address:$ip" ||
    as_vp "/usr/bin/openssl ecparam -name prime256v1 -genkey -noout -out /var/lib/vp/tls/server.key &&
      /usr/bin/openssl req -new -key /var/lib/vp/tls/server.key -subj '/CN=vp broker' -out /var/lib/vp/tls/server.csr &&
      printf 'subjectAltName=IP:$ip\nextendedKeyUsage=serverAuth\nbasicConstraints=critical,CA:FALSE\n' >/var/lib/vp/tls/ext &&
      /usr/bin/openssl x509 -req -in /var/lib/vp/tls/server.csr -CA /var/lib/vp/ca/ca.crt -CAkey /var/lib/vp/ca/ca.key -CAcreateserial -CAserial /var/lib/vp/tls/serial \
        -days 825 -sha256 -extfile /var/lib/vp/tls/ext -out /var/lib/vp/tls/server.crt 2>/dev/null && rm -f /var/lib/vp/tls/server.csr /var/lib/vp/tls/ext"
fi
sudo test -f /var/lib/vp/mgmt-token || as_vp "/usr/bin/openssl rand -hex 24 >/var/lib/vp/mgmt-token"
sudo test -f /etc/vp/backup/.ssh/id_ed25519 ||
  as_vp "ssh-keygen -q -t ed25519 -N '' -C 'vp-backup@$(hostname -s)' -f /etc/vp/backup/.ssh/id_ed25519"
printf '%s\n' 'Host *' '  BatchMode yes' '  IdentityFile /etc/vp/backup/.ssh/id_ed25519' \
  '  UserKnownHostsFile /etc/vp/backup/.ssh/known_hosts' '  StrictHostKeyChecking accept-new' '  ConnectTimeout 20' '  ServerAliveInterval 30' |
  sudo -u _vp tee /etc/vp/backup/.ssh/config >/dev/null
if ! sudo test -f /var/lib/vp/backup.pub -o -f /var/lib/vp/backup.crt; then
  backup_key=$(as_vp "VP_STATE=/var/lib/vp /usr/local/lib/vp/vp backup init 2>/dev/null")
fi
[[ -z $store ]] || as_vp "grep -qxF $store /var/lib/vp/import 2>/dev/null || echo $store >>/var/lib/vp/import"
sudo chmod 644 /var/lib/vp/ca/ca.crt
[[ $net != local ]] || sudo install -m 644 /var/lib/vp/ca/ca.crt /etc/vp/ca.crt

sudo tee /usr/local/lib/vp/launch >/dev/null <<'EOF'
#!/bin/sh
set -a
. /etc/vp/broker.env
set +a
export VP_STATE=/var/lib/vp VP_BASE=/etc/vp/iron-proxy.base.yaml VP_BACKUP_KEY=/etc/vp/backup.key HOME=/var/lib/vp VP_BROKER_ENV=/etc/vp/broker.env
export PATH=/usr/local/lib/vp:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin
cd /var/lib/vp
case $1 in
proxy)
  exec sudo -E -u _vp /bin/sh -c 'VP_NO_RELOAD=1 /usr/local/lib/vp/vp apply || exit
    IRON_MANAGEMENT_API_KEY=$(cat /var/lib/vp/mgmt-token) /usr/local/lib/vp/vp supervise proxy -- /usr/local/lib/vp/iron-proxy -config /var/lib/vp/iron-proxy.yaml 2>&1 | /usr/local/lib/vp/vp log /var/lib/vp/audit.log >/dev/null' ;;
serve)
  export VP_RUN_AS="$(id -u _vp):$(id -g _vp)" USER=_vp LOGNAME=_vp
  exec /bin/sh -c '/usr/local/lib/vp/vp serve --listen "$VP_ADDR:9094" --ui "$VP_UI_ADDR:9095" 2>&1 | sudo -u _vp /usr/local/lib/vp/vp log /var/lib/vp/vp.log >/dev/null' ;;
cli)
  shift
  exec sudo --preserve-env=HOME,PATH,OP_SERVICE_ACCOUNT_TOKEN,VP_OP_VAULT,VP_OP,BWS_ACCESS_TOKEN,VP_BWS_PROJECT,BWS_SERVER_URL,VP_BWS,VAULT_ADDR,VAULT_TOKEN,VP_VAULT_MOUNT,VAULT_NAMESPACE,VAULT_CACERT,VP_AWS_SM_REGION,AWS_ACCESS_KEY_ID,AWS_SECRET_ACCESS_KEY,AWS_SESSION_TOKEN,AWS_REGION,AWS_ENDPOINT_URL_SECRETS_MANAGER,VP_AWS -u _vp /usr/local/bin/vp "$@" ;;
backup)
  export VP_BACKUP_DIR=/var/lib/vp-backups HOME=/etc/vp/backup
  exec sudo -E -u _vp /bin/sh -c 'exec /usr/local/lib/vp/vp backup run >>/var/lib/vp/vp.log 2>&1' ;;
*) echo "usage: launch proxy|serve|backup|cli" >&2; exit 2 ;;
esac
EOF
sudo chmod 755 /usr/local/lib/vp/launch
read_only=$(for c in "check" "check --json" "version" "--version" "update status"; do printf '/usr/local/lib/vp/launch cli %s, ' "$c"; done)
printf '%%admin ALL=(root) NOPASSWD: %s\n' "${read_only%, }" >"$tmp/sudoers"
if /usr/sbin/visudo -cqf "$tmp/sudoers" >/dev/null; then sudo install -m 440 -o root -g wheel "$tmp/sudoers" /etc/sudoers.d/vp; else sudo rm -f /etc/sudoers.d/vp; fi
daemon() {
  local l=$1; shift
  sudo tee "$(plist "$l")" >/dev/null <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$l</string>
$(printf '  %s\n' "$@")
  <key>StandardErrorPath</key><string>/var/log/vp-launch.log</string>
</dict>
</plist>
EOF
  sudo chmod 644 "$(plist "$l")"
}
always='<key>RunAtLoad</key><true/> <key>KeepAlive</key><true/> <key>ThrottleInterval</key><integer>3</integer>'
daemon vp.proxy "<key>ProgramArguments</key><array><string>/usr/local/lib/vp/launch</string><string>proxy</string></array>" "$always"
daemon vp.serve "<key>ProgramArguments</key><array><string>/usr/local/lib/vp/launch</string><string>serve</string></array>" "$always"
daemon vp.backup "<key>ProgramArguments</key><array><string>/usr/local/lib/vp/launch</string><string>backup</string></array>" \
  '<key>StartCalendarInterval</key><dict><key>Minute</key><integer>0</integer></dict>'
daemon vp.update "<key>ProgramArguments</key><array><string>/usr/local/lib/vp/update.sh</string><string>tick</string></array>" \
  "<key>StartCalendarInterval</key><dict><key>Hour</key><integer>$((RANDOM % 24))</integer><key>Minute</key><integer>$((RANDOM % 60))</integer></dict>"
if ! sudo launchctl print system/vp.update >/dev/null 2>&1; then
  sudo launchctl enable system/vp.update
  sudo launchctl bootstrap system "$(plist vp.update)"
  [[ -n ${VP_UPDATING:-} ]] || sudo launchctl kickstart system/vp.update
fi
if [[ $awake == on ]]; then
  daemon vp.awake '<key>ProgramArguments</key><array><string>/usr/bin/caffeinate</string><string>-s</string></array>' "$always"
else
  sudo rm -f "$(plist vp.awake)"
fi
for l in $labels; do
  [[ -f $(plist "$l") ]] || continue
  sudo launchctl enable "system/$l"
  sudo launchctl bootstrap system "$(plist "$l")"
done
sudo launchctl kickstart system/vp.backup

up() { nc -z -G 2 "$bind" 8080 2>/dev/null && nc -z -G 2 "$bind" 9094 2>/dev/null; }
for _ in $(seq 30); do up && break; sleep 1; done
up || { echo "the services did not come up:" >&2; sudo tail -5 /var/log/vp-launch.log /var/lib/vp/audit.log /var/lib/vp/vp.log >&2; exit 1; }
silent() { curl -sk -m 10 -o /dev/null "$scheme://$bind:$1/"; [[ $? == 28 ]]; }
for port in 9094 8080; do
  if [[ $net != local ]] && silent $port; then
    warn_hard "WARNING: $bind:$port accepts connections but never answers them, so machines can't use this broker." \
      "On a Mac that is the application firewall holding them for a program it wasn't told to allow. Check with:" \
      "  vp check" "and allow the broker's programs with:" \
      "  sudo $fw --add /usr/local/lib/vp/vp; sudo $fw --unblockapp /usr/local/lib/vp/vp" \
      "  sudo $fw --add /usr/local/lib/vp/iron-proxy; sudo $fw --unblockapp /usr/local/lib/vp/iron-proxy"
    warnings+=(no-answer-$port)
  fi
done
if [[ $bind != "$ip" ]] && ! nc -z -G 5 "$ip" 9094 2>/dev/null; then
  echo "warning: the broker listens on $bind, but $ip:9094 doesn't answer from here. That is expected where the NAT doesn't loop back. If a machine's install line can't connect, forward TCP 9094 and 8080 on $ip to this Mac ($bind), or re-run with --bind ADDR." >&2
  warnings+=(ports-unchecked)
fi
page=${url:-http://$ui:9095/}setup#token=$(sudo cat /var/lib/vp/ui-token)
cat <<EOF

The broker is running (launchd: vp.proxy, vp.serve): proxy $scheme://$ip:8080, machines $scheme://$ip:9094.$([[ -z $notailnet ]] || echo "
No tailnet: both take TLS only, and machines are identified by their token alone. Add one with: vp machine add NAME any")
Binaries: broker-$want ($arch), checked against install/broker-builds.sha256.
Proxy CA sha256: $(sudo shasum -a 256 /var/lib/vp/ca/ca.crt | cut -d' ' -f1)
vp builds for machines (install/release.sh reproduces them on Linux):
$(sed 's/^/  /' /usr/local/lib/vp/dist/SHA256SUMS)
$(if [[ -n $url && -n $owner ]]; then
  echo "Owner page: $url   (from your other devices you are signed in as $owner through the tailnet;"
  echo "  on this Mac, sign in with the owner token: sudo cat /var/lib/vp/ui-token)"
else
  echo "Owner page: ${url:-http://$ui:9095/}#token=\$(sudo cat /var/lib/vp/ui-token)$([[ $ui == 127.0.0.1 && -z $url ]] && echo "   (loopback: $ip is not a tailnet address)")"
  [[ $ui != 127.0.0.1 || -n $url || $net == local ]] || echo "  It answers only on this Mac. From another computer, forward it first: ssh -L 9095:127.0.0.1:9095 $(id -un)@$ip, then open the same address there."
fi)
$(stores_summary 'brew install 1password-cli')   (settings in /etc/vp/broker.env, root only)
Sleep: agents fail while this Mac sleeps or is off the tailnet, and work again on wake.
  $(if [[ $awake == on ]]; then echo "--stay-awake: it doesn't sleep while on power (--allow-sleep undoes it)."; else echo "To keep it awake while on power: $again --stay-awake"; fi)

Backups: on, hourly, into /var/lib/vp-backups, encrypted to a key this Mac doesn't keep.$([[ -z $backup_key ]] || printf '\n  Save this backup key in your password manager now. It is shown only once, and no backup restores without it:\n  %s' "$backup_key")
$(if ! sudo test -s /etc/vp/update/site; then
  echo "Updates: run the install line again. This install has no pinned release key, so automatic updates aren't available."
elif [[ $(sudo cat /etc/vp/update/auto 2>/dev/null) == on ]]; then
  echo "Automatic updates: on. Once a day it installs a newer signed release and rolls back by itself if a check fails (vp update off)."
else
  echo "Automatic updates: off. Turn them on with: vp update on   (either way, vp version and the owner page say when a release is out)"
fi)

Licence: Apache-2.0, /usr/local/lib/vp/LICENSE. Third-party licences: /usr/local/lib/vp/THIRD_PARTY_NOTICES.

Next: the setup page walks you through the rest: $([[ -n $url ]] && echo "${url}setup" || echo "http://$ui:9095/setup#token=\$(sudo cat /var/lib/vp/ui-token)")
Or in the terminal:
  vp secret add anthropic op:op://<vault>/<item>/<field>   a key in your password manager, by reference (vp store list shows them)
$(if [[ $net == tailnet ]]; then echo "  vp machine add laptop <its tailnet IP>   prints a one-time line to run on that machine (or: vp machine import)"
elif [[ $net == local ]]; then echo "  vp machine add laptop 127.0.0.1, then on this Mac: vp enroll <the vpe_ code it prints>   (not its curl line: on the broker that replaces vp)"
else echo "  vp machine add laptop any      prints a one-time line to run on that machine"; fi)
  Then: vp grant anthropic --machine laptop --provider anthropic
$(if [[ $again == "$repo/install/broker.sh" ]]; then
  echo "Upgrade: git -C $repo pull && $repo/install/broker.sh.  Uninstall: $repo/install/broker.sh --uninstall"
else
  echo "Upgrade: run the same line again.  Uninstall: /usr/local/lib/vp/broker-macos.sh --uninstall"
fi)
EOF
echo "vp-setup: ok network=$net broker=$scheme://$ip:9094 warnings=$(IFS=,; echo "${warnings[*]:-none}")"
if [[ -n $open ]]; then
  opener=$(umask 077 && mktemp -d)
  printf '<meta http-equiv="refresh" content="0;url=%s">\n' "$page" >"$opener/owner-page.html"
  open "$opener/owner-page.html" 2>/dev/null || true
  (sleep 30; rm -rf "$opener") >/dev/null 2>&1 &
fi
