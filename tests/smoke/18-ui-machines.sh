tsf=.state/tailscale-status.json
cat >"$tsf" <<'JSON'
{"BackendState": "Running",
 "Self": {"HostName": "broker", "DNSName": "smoke-ts-broker.tail1a2b3.ts.net.", "Tags": ["tag:agent"], "OS": "linux", "TailscaleIPs": ["100.101.102.103"]},
 "Peer": {"nodekey:2222": {"HostName": "Smoke VM", "DNSName": "smoke-ts-vm.tail1a2b3.ts.net.", "Tags": ["tag:agent"], "OS": "linux", "TailscaleIPs": ["127.0.0.2", "fd7a:115c:a1e0::2"]},
          "nodekey:4444": {"HostName": "Owner Laptop", "DNSName": "smoke-ts-laptop.tail1a2b3.ts.net.", "OS": "macOS", "TailscaleIPs": ["100.101.102.104"]},
          "nodekey:5555": {"HostName": "reg", "DNSName": "smoke-ts-reg.tail1a2b3.ts.net.", "Tags": ["tag:agent"], "OS": "linux", "TailscaleIPs": ["127.0.0.9"]},
          "nodekey:3333": {"HostName": "pending", "DNSName": "smoke-ts-pending.tail1a2b3.ts.net.", "Tags": ["tag:agent"], "TailscaleIPs": null}}}
JSON
$vp machine add smoke-ts-reg 127.0.0.9 >/dev/null
check "ui tailnet: only unregistered tag:agent peers (not the broker, the laptop or a registered one)" \
  "smoke-ts-vm 127.0.0.2,fd7a:115c:a1e0::2 tag:agent linux|" \
  "$(uapi $ui/api/tailnet | jq -r '(.peers[] | "\(.name) \(.ips | join(",")) \(.tags | join(",")) \(.os)"), .error' | paste -sd'|')"
check "ui tailnet: needs the owner token" "401 401" "$(ucode $ui/api/tailnet) $(ucode -d name=smoke-ts-vm $ui/api/machine)"
check "ui add machine: refuses the broker, an untagged peer, a registered one, an unknown name" "400 400 409 400" \
  "$(for n in smoke-ts-broker smoke-ts-laptop smoke-ts-reg smoke-ts-nope; do uapi -o /dev/null -w '%{http_code} ' -d "name=$n" $ui/api/machine; done | sed 's/ $//')"
check "ui add machine: the refusals say why" "1 1" \
  "$(uapi -d name=smoke-ts-broker $ui/api/machine | grep -c 'is this broker') $(uapi -d name=smoke-ts-laptop $ui/api/machine | grep -c 'not tagged tag:agent')"
added=$(uapi -d name=smoke-ts-vm $ui/api/machine)
code=$(jq -r .install <<<"$added" | grep -oE 'vpe_[0-9a-f]+')
check "ui add machine: adds the peer and answers with its own install command" \
  "smoke-ts-vm|curl -sS -H 'Authorization: Bearer $code' http://127.0.0.1:9094/v1/install | sh" "$(jq -r '"\(.machine)|\(.install)"' <<<"$added")"
check "ui add machine: registered with the name and IPs vp machine import gives it, waiting to enroll" "smoke-ts-vm	127.0.0.2,fd7a:115c:a1e0::2|pending" \
  "$($vp machine list | grep '^smoke-ts-vm' | cut -f1,2)|$(uapi $ui/api/state | jq -r '.machines[] | select(.name == "smoke-ts-vm") | .token')"
$vp grant mock-openai-key --machine smoke-ts-vm --var SMOKE_TS_OPENAI --host httpbin.org --path '/anything/openai/*' >/dev/null 2>&1
check "ui add machine: its grant is bound to its tailnet IPs" "1" "$(grep -c 'allow_from: \["127.0.0.2", "fd7a:115c:a1e0::2"\]' .state/iron-proxy.yaml)"
check "ui tailnet: the added peer leaves the list" "0" "$(uapi $ui/api/tailnet | jq '.peers | length')"
check "ui state: the install command for vp serve --listen, the new machine waiting" "curl -sS -H 'Authorization: Bearer vpe_…' http://127.0.0.1:9094/v1/install | sh 0" \
  "$(uapi $ui/api/state | jq -r '"\(.install) \(.machines[] | select(.name == "smoke-ts-vm") | .installed)"')"
dist=${VP_DIST:-../target/release/dist}; stub_dist=
[[ -f $dist/SHA256SUMS ]] || { mkdir -p "$dist" && echo "$(printf '0%.0s' {1..64})  vp-linux-x86_64" >"$dist/SHA256SUMS" && stub_dist=1; }
t0=$(date +%s)
check "ui state: the machine fetches the installer with its code, not without" "200 401" \
  "$(ucode --interface 127.0.0.2 -H "Authorization: Bearer $code" http://127.0.0.1:9094/v1/install) $(ucode --interface 127.0.0.2 http://127.0.0.1:9094/v1/install)"
inst=$(uapi $ui/api/state | jq -r '.machines[] | select(.name == "smoke-ts-vm") | .installed')
check "ui state: installed is when it first fetched it" "1" "$(( inst >= t0 && inst <= $(date +%s) ))"
sleep 1.1; ucode --interface 127.0.0.2 -H "Authorization: Bearer $code" http://127.0.0.1:9094/v1/install >/dev/null
check "ui state: a second fetch keeps the first time" "$inst" "$(uapi $ui/api/state | jq -r '.machines[] | select(.name == "smoke-ts-vm") | .installed')"
[[ -n $stub_dist ]] && rm -f "$dist/SHA256SUMS" && rmdir "$dist" 2>/dev/null
other_tok=$(enroll_other <<<"$code")
check "ui state: enrolled with that code" "vpm_ enrolled" "${other_tok:0:4} $(uapi $ui/api/state | jq -r '.machines[] | select(.name == "smoke-ts-vm") | .token')"
recode=$(uapi -d name=smoke-ts-vm $ui/api/machine/code)
check "ui new install command: a new code; the old token stops working at once" "smoke-ts-vm 1 pending 401" \
  "$(jq -r .machine <<<"$recode") $(jq -r .install <<<"$recode" | grep -c "Bearer vpe_") $(uapi $ui/api/state | jq -r '.machines[] | select(.name == "smoke-ts-vm") | .token') $(env_status "$other_tok" | cut -d' ' -f1)"
check "ui new install command: needs the owner token; unknown machine is 404" "401 404" \
  "$(ucode -d name=smoke-ts-vm $ui/api/machine/code) $(uapi -o /dev/null -w '%{http_code}' -d name=nope $ui/api/machine/code)"
sed -i '/^smoke-ts-vm\t/s/:[0-9]*$/:1/' .state/machines.tsv
check "ui state: an expired enrollment is not pending" "expired" "$(uapi $ui/api/state | jq -r '.machines[] | select(.name == "smoke-ts-vm") | .token')"
check "enroll: an expired code is refused" "401" \
  "$(curl -s --interface 127.0.0.2 -o /dev/null -w '%{http_code}' -X POST -H "Authorization: Bearer $(jq -r .install <<<"$recode" | grep -oE 'vpe_[0-9a-f]+')" http://127.0.0.1:9094/v1/enroll)"
sed -i '/^smoke-ts-vm\t/s/\tenroll:.*$/\tunknown-credential/' .state/machines.tsv
check "ui state: an unrecognized credential is invalid, never enrolled" "invalid 401" \
  "$(uapi $ui/api/state | jq -r '.machines[] | select(.name == "smoke-ts-vm") | .token') $(env_status | cut -d' ' -f1)"
$vp revoke --machine smoke-ts-vm >/dev/null
check "ui state: a revoked token shows as revoked" "revoked" "$(uapi $ui/api/state | jq -r '.machines[] | select(.name == "smoke-ts-vm") | .token')"
$vp machine rm smoke-ts-vm >/dev/null; $vp machine rm smoke-ts-reg >/dev/null
check "ui state: a removed machine's install time goes with it" "0" "$(grep -c '^smoke-ts-vm' .state/installs.tsv)"
sed -i 's/"Running"/"Stopped"/' "$tsf"
check "ui tailnet: Tailscale down, no peers and the reason in words" "0 1" \
  "$(uapi $ui/api/tailnet | jq -r '"\(.peers | length) \(.error | test("Tailscale is not running"))"' | sed 's/true/1/')"
rm -f "$tsf"
