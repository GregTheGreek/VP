vms_new() {
  local opts=() m
  while [[ ${1:-} == --* ]]; do opts+=("$1" "$2"); shift 2; done
  for m in "$@"; do
    boxd machine get "$m" --json >/dev/null 2>&1 || boxd machine new "$m" --isolated --no-ssh "${opts[@]}" --json >/dev/null &
  done
  wait
  for m in "$@"; do
    boxd machine get "$m" 2>/dev/null | grep -q 'isolated: yes' || { echo "$m is missing or not isolated: remove it and run again" >&2; return 1; }
  done
}

vm_wait() {
  for _ in $(seq 60); do
    boxd machine exec "$1" -- bash -c 'getent hosts github.com >/dev/null' >/dev/null 2>&1 && return
    sleep 2
  done
  echo "$1 is not answering boxd machine exec" >&2
  return 1
}

wg_key() {
  boxd machine exec "$1" -- bash -c "for _ in 1 2 3 4 5; do command -v wg >/dev/null && break
      sudo apt-get -qq update >/dev/null 2>&1; sudo DEBIAN_FRONTEND=noninteractive apt-get -qq install -y wireguard-tools >/dev/null 2>&1; sleep 2; done
    sudo sh -c 'umask 077; test -f /etc/wireguard/key || wg genkey >/etc/wireguard/key; wg pubkey </etc/wireguard/key'" 2>/dev/null | tail -1
}

wg_star() {
  local hub=$1 m i endpoint hkey peers= keys=()
  shift
  for m in "$hub" "$@"; do vm_wait "$m" || return 1; done
  udp_endpoint() { boxd machine proxy list --vm "$hub" 2>/dev/null | awk '$0 ~ /51820/ && $0 ~ /udp/ { for (i = 1; i <= NF; i++) if ($i ~ /\.boxd\.sh:[0-9]+$/) print $i }' | head -1; }
  endpoint=$(udp_endpoint)
  [[ -n $endpoint ]] || { boxd machine proxy add --vm "$hub" --port 51820 --raw --udp >/dev/null 2>&1; endpoint=$(udp_endpoint); }
  [[ -n $endpoint ]] || { echo "could not publish $hub's WireGuard port" >&2; return 1; }
  hkey=$(wg_key "$hub")
  [[ -n $hkey ]] || { echo "$hub: wireguard-tools did not install" >&2; return 1; }
  i=2
  for m in "$@"; do
    keys[i]=$(wg_key "$m")
    [[ -n ${keys[i]} ]] || { echo "$m: wireguard-tools did not install" >&2; return 1; }
    peers+="'[Peer]' 'PublicKey = ${keys[i]}' 'AllowedIPs = 10.78.0.$i/32' "
    boxd machine exec "$m" -- bash -c "printf '%s\n' '[Interface]' 'Address = 10.78.0.$i/24' 'PostUp = wg set %i private-key /etc/wireguard/key' \
      '[Peer]' 'PublicKey = $hkey' 'AllowedIPs = 10.78.0.1/32' 'Endpoint = $endpoint' 'PersistentKeepalive = 5' |
      sudo tee /etc/wireguard/wg0.conf >/dev/null && sudo systemctl enable --quiet wg-quick@wg0 && sudo systemctl restart wg-quick@wg0" >/dev/null 2>&1
    i=$((i + 1))
  done
  boxd machine exec "$hub" -- bash -c "printf '%s\n' '[Interface]' 'Address = 10.78.0.1/24' 'ListenPort = 51820' 'PostUp = wg set %i private-key /etc/wireguard/key' $peers |
    sudo tee /etc/wireguard/wg0.conf >/dev/null && sudo systemctl enable --quiet wg-quick@wg0 && sudo systemctl restart wg-quick@wg0" >/dev/null 2>&1
  for m in "$@"; do
    boxd machine exec "$m" -- bash -c 'for _ in $(seq 30); do ping -c1 -W1 10.78.0.1 >/dev/null 2>&1 && exit 0; sleep 1; done; exit 1' >/dev/null 2>&1 ||
      { echo "$m does not reach $hub over WireGuard" >&2; return 1; }
  done
}

wg_ip() {
  boxd machine exec "$1" -- bash -c 'ip -4 -o addr show wg0' 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | grep -E '^[0-9.]+$'
}

vm_ip() {
  local ip
  vm_wait "$1" || return 1
  for _ in $(seq 30); do
    ip=$(wg_ip "$1") && { echo "$ip"; return; }
    sleep 2
  done
  echo "$1 has no WireGuard address" >&2
  return 1
}

mock_aws_sm() {
  local m=$1
  shift
  boxd machine exec "$m" -- bash -c "command -v aws >/dev/null || { cd /tmp && curl -fsSL -o awscli.zip https://awscli.amazonaws.com/awscli-exe-linux-\$(uname -m).zip &&
      unzip -qo awscli.zip && sudo ./aws/install >/dev/null || echo 'installing the AWS CLI failed'; }
    . ~/vp/tests/fakes/mock-aws-sm.env
    unset VP_AWS
    systemctl is-active --quiet vp-test-aws-sm || { sudo mkdir -p /opt/aws-sm && sudo cp ~/vp/tests/fakes/mock-aws-sm.py /opt/aws-sm/ &&
      printf '%s\n' '[Service]' 'Environment=FAKE_AWS_SM_STORE=/opt/aws-sm' 'ExecStart=/usr/bin/python3 /opt/aws-sm/mock-aws-sm.py 18790' '[Install]' 'WantedBy=multi-user.target' |
        sudo tee /etc/systemd/system/vp-test-aws-sm.service >/dev/null && sudo systemctl daemon-reload && sudo systemctl enable --now vp-test-aws-sm 2>&1 | grep -v Created; }
    sudo grep -q '^AWS_ENDPOINT_URL_SECRETS_MANAGER=' /etc/vp/broker.env || printf '%s\n' AWS_ENDPOINT_URL_SECRETS_MANAGER=\$AWS_ENDPOINT_URL_SECRETS_MANAGER \
      AWS_ACCESS_KEY_ID=\$AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY=\$AWS_SECRET_ACCESS_KEY AWS_REGION=\$AWS_REGION VP_AWS_SM_REGION=\$VP_AWS_SM_REGION | sudo tee -a /etc/vp/broker.env >/dev/null
    for _ in \$(seq 20); do aws secretsmanager list-secrets >/dev/null 2>&1 && break; sleep 0.5; done
    for kv in $*; do aws secretsmanager create-secret --name fixture/\${kv%%=*} --secret-string \${kv#*=} >/dev/null 2>&1 || echo \"creating fixture/\${kv%%=*} in mock-aws-sm failed\"; done
    vp restart >/dev/null 2>&1 || echo 'vp restart failed'" 2>&1
}
