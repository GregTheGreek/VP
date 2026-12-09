#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
export PATH="$HOME/.local/bin:$PATH" BOXD_TOKEN="${BOXD_TOKEN:-${BOXD_API_KEY:-}}" BOXD_REGION="${BOXD_REGION:-fra}"
[[ -n "$BOXD_TOKEN" ]] || { echo "set BOXD_TOKEN or BOXD_API_KEY to a boxd API key" >&2; exit 1; }
command -v boxd >/dev/null || { echo "install the boxd CLI first" >&2; exit 1; }
n=${1:-2} p=${VP_PREFIX:-vp}
broker=$p-broker
machines=() && for i in $(seq "$n"); do machines+=("$p-agent-$i"); done
egress=${VP_EGRESS:-api.openai.com,api.stripe.com,api.github.com,github.com,*.1password.com,*.1passwordservices.com}

on() { local m=$1; shift; boxd machine exec "$m" -- bash -c "$*"; }

for m in "$broker" "${machines[@]}"; do
  boxd machine get "$m" --json >/dev/null 2>&1 && continue
  extra=() && [[ $m != "$broker" ]] || extra=(--auto-hibernate-timeout 0)
  boxd machine new "$m" --isolated --no-ssh "${extra[@]}" --json >/dev/null
done
for m in "$broker" "${machines[@]}"; do
  boxd machine get "$m" | grep -q 'isolated: yes' || { echo "$m exists and is not isolated: remove it first" >&2; exit 1; }
  boxd machine config set "$m" ssh off >/dev/null
  boxd machine config set "$m" bot-protection on >/dev/null
  boxd machine proxy set-port --vm "$m" --port 1 >/dev/null
done
boxd machine config set "$broker" auto-hibernate.timeout 0 >/dev/null

wgport=$(boxd machine proxy list --vm "$broker" 2>/dev/null | awk '$0 ~ /51820/ && $0 ~ /udp/ { for (i = 1; i <= NF; i++) if ($i ~ /:[0-9]+$/) { sub(/.*:/, "", $i); print $i } }' | head -1)
[[ -n $wgport ]] || wgport=$(boxd machine proxy add --vm "$broker" --port 51820 --raw --udp 2>&1 | sed -n 's/.*\.boxd\.sh:\([0-9]*\).*/\1/p')
[[ -n $wgport ]] || { echo "could not publish the broker's WireGuard port" >&2; exit 1; }
endpoint=$broker.boxd.sh:$wgport
keyof() {
  on "$1" "command -v wg >/dev/null || { sudo apt-get -qq update && sudo DEBIAN_FRONTEND=noninteractive apt-get -qq install -y wireguard-tools; } >/dev/null 2>&1
    sudo sh -c 'umask 077; test -f /etc/wireguard/key || wg genkey >/etc/wireguard/key; wg pubkey </etc/wireguard/key'" | tail -1
}
bkey=$(keyof "$broker")
peers=
for i in "${!machines[@]}"; do
  a=${machines[$i]} ip=10.77.0.$((i + 2))
  akey=$(keyof "$a")
  peers+=$'\n'"[Peer]"$'\n'"PublicKey = $akey"$'\n'"AllowedIPs = $ip/32"$'\n'
  on "$a" "printf '%s\n' '[Interface]' 'Address = $ip/24' 'PostUp = wg set %i private-key /etc/wireguard/key' \
    '[Peer]' 'PublicKey = $bkey' 'AllowedIPs = 10.77.0.1/32' 'Endpoint = $endpoint' 'PersistentKeepalive = 25' |
    sudo tee /etc/wireguard/wg0.conf >/dev/null && sudo systemctl enable --quiet wg-quick@wg0 && sudo systemctl restart wg-quick@wg0"
done
on "$broker" "printf '%s\n' '[Interface]' 'Address = 10.77.0.1/24' 'ListenPort = 51820' 'PostUp = wg set %i private-key /etc/wireguard/key' '$peers' |
  sudo tee /etc/wireguard/wg0.conf >/dev/null && sudo systemctl enable --quiet wg-quick@wg0 && sudo systemctl restart wg-quick@wg0"

on "$broker" "sudo rm -f /usr/local/share/ca-certificates/boxd-egress.crt && sudo update-ca-certificates --fresh >/dev/null 2>&1
  sudo systemctl disable --now --quiet docker.socket docker.service containerd.service nginx.service 2>/dev/null; sudo gpasswd -d boxd docker >/dev/null 2>&1 || true
  echo 'kernel.core_pattern=|/bin/false' | sudo tee /etc/sysctl.d/90-vp-nocore.conf >/dev/null && sudo sysctl -q -p /etc/sysctl.d/90-vp-nocore.conf"
boxd machine egress "$broker" --clear >/dev/null
tgz=$(mktemp) && trap 'rm -f "$tgz"' EXIT
git ls-files -co --exclude-standard -z | tar --null -T - -czf "$tgz"
boxd machine cp "$tgz" "$broker:/tmp/vp.tgz" >/dev/null
on "$broker" "rm -rf ~/vp && mkdir -p ~/vp && tar -xzf /tmp/vp.tgz -C ~/vp && rm /tmp/vp.tgz && ~/vp/install/broker.sh --ip 10.77.0.1"
boxd machine egress "$broker" "$egress" >/dev/null

for i in "${!machines[@]}"; do
  a=${machines[$i]} ip=10.77.0.$((i + 2))
  on "$a" "rm -rf ~/.claude/skills/{boxd,run-automations,boxd-setup-hermes} ~/.codex/skills/{boxd,run-automations,boxd-setup-hermes}"
  if on "$a" "test -s ~/.config/vp/token"; then
    on "$a" 'curl -sS -H "Authorization: Bearer $(cat ~/.config/vp/token)" http://10.77.0.1:9094/v1/install | sh'
  else
    line=$(on "$broker" "vp machine rm ${a#"$p-"} >/dev/null 2>&1; vp machine add ${a#"$p-"} $ip" | grep -o "curl -sS -H 'Authorization: Bearer vpe_[^']*' http://[0-9.:]*/v1/install | sh" | head -1)
    [[ -n $line ]] || { echo "no installer line for $a" >&2; exit 1; }
    on "$a" "$line"
  fi
  on "$a" "mkdir -p ~/.codex && { grep -q openai-vp ~/.codex/config.toml 2>/dev/null || printf '%s\n' '[model_providers.openai-vp]' \
    'name = \"OpenAI through vp\"' 'base_url = \"https://api.openai.com/v1\"' 'env_key = \"OPENAI_API_KEY\"' 'wire_api = \"responses\"' >>~/.codex/config.toml; }"
  boxd machine egress "$a" "$broker.boxd.sh" >/dev/null
done

cat <<EOF

Broker $broker (10.77.0.1 over WireGuard, $endpoint), machines ${machines[*]}.
On the broker: boxd connect $broker, then vp secret add / vp grant (install/README.md).
EOF
