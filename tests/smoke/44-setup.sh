wz=$PWD/.state/wizard
wz_vp=$PWD/$vp
rm -rf "$wz" && mkdir -p "$wz/.state/ca" && chmod 700 "$wz" "$wz/.state"
cp .state/ca/ca.crt .state/ca/ca.key "$wz/.state/ca/"
openssl rand -hex 24 >"$wz/.state/mgmt-token"
wz_pids=()
wz_env=(env -u VAULT_ADDR -u VAULT_TOKEN -u VP_VAULT_MOUNT -u VAULT_NAMESPACE -u VP_OP_VAULT -u OP_SERVICE_ACCOUNT_TOKEN -u BWS_ACCESS_TOKEN -u VP_BWS_PROJECT
  -u VP_AWS_SM_REGION -u VP_FAKE_STORE_A -u VP_FAKE_STORE_B -u VP_UI_URL -u VP_TOKEN_FILE -u VP_OWNER
  VP_OP="$wz/no-op-cli/op" VP_BWS="$here/fakes/fake-bws" VP_STATE="$wz/.state" VP_BASE="$PWD/iron-proxy.base.yaml" VP_MGMT=127.0.0.1:19392 VP_BROKER=http://127.0.0.1:19394 VP_PROXY=http://127.0.0.1:19380)
(cd "$wz" && "${wz_env[@]}" VP_NO_RELOAD=1 "$wz_vp" apply >/dev/null)
(cd "$wz" && exec env HTTPS_PROXY=http://127.0.0.1:18781 HTTP_PROXY=http://127.0.0.1:18781 NO_PROXY=localhost,127.0.0.1 SSL_CERT_FILE="$here/.state/upstream/trust.pem" \
  IRON_PROXY_UPSTREAM_DENY_CIDRS=169.254.169.254/32 IRON_MANAGEMENT_API_KEY="$(cat "$wz/.state/mgmt-token")" IRON_PROXY_TUNNEL_LISTEN=127.0.0.1:19380 \
  IRON_PROXY_HTTP_LISTEN=127.0.0.1:19381 IRON_PROXY_HTTPS_LISTEN=127.0.0.1:19382 IRON_METRICS_LISTEN=127.0.0.1:19383 IRON_MANAGEMENT_LISTEN=127.0.0.1:19392 \
  VP_STATE="$wz/.state" setsid bash -c '"$1" supervise proxy -- "$0" -config .state/iron-proxy.yaml 2>&1 | "$1" log .state/audit.log >/dev/null' "$here/.state/bin/iron-proxy" "$wz_vp") &
wz_pids+=($!)
cat >"$wz/tailscale-status.json" <<'JSON'
{"BackendState": "Running",
 "Self": {"HostName": "broker", "DNSName": "wizard-broker.tail1a2b3.ts.net.", "OS": "linux", "Online": true, "TailscaleIPs": ["100.101.102.103"]},
 "Peer": {"a": {"HostName": "Old NUC", "DNSName": "wizard-nuc.tail1a2b3.ts.net.", "OS": "linux", "Online": false, "TailscaleIPs": ["100.101.102.106"]},
          "b": {"HostName": "box", "DNSName": "wizard-box.tail1a2b3.ts.net.", "OS": "linux", "Online": true, "Tags": ["tag:agent"], "TailscaleIPs": ["100.101.102.105", "fd7a:115c:a1e0::5"]},
          "c": {"HostName": "Mac", "DNSName": "wizard-mac.tail1a2b3.ts.net.", "OS": "macOS", "Online": true, "TailscaleIPs": ["100.101.102.104"]},
          "d": {"HostName": "phone", "DNSName": "wizard-phone.tail1a2b3.ts.net.", "OS": "iOS", "Online": true, "TailscaleIPs": ["100.101.102.107"]},
          "e": {"HostName": "laptop", "DNSName": "wizard-laptop.tail1a2b3.ts.net.", "OS": "linux", "Online": true, "TailscaleIPs": ["127.0.0.1"]}}}
JSON
(cd "$wz" && exec "${wz_env[@]}" VP_TAILSCALE="$here/fakes/fake-tailscale" FAKE_TS_STATUS="$wz/tailscale-status.json" setsid "$wz_vp" serve --listen 127.0.0.1:19394 --ui 127.0.0.1:19395 --interval 3600 >serve.log 2>&1) &
wz_pids+=($!)
for _ in $(seq 60); do port_up 19395 && port_up 19380 && break; sleep 0.25; done
wui=http://127.0.0.1:19395
wtok=$(cat "$wz/.state/ui-token")
wapi() { curl -s -H "Authorization: Bearer $wtok" "$@"; }
wcode() { curl -s -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $wtok" "$@"; }
wnext() { wapi $wui/api/setup | jq -r .next; }
wdone() { wapi $wui/api/setup | jq -r '[.steps[] | select(.done) | .id] | join(" ")'; }

check "setup: /setup serves the owner page, and its API wants the owner token" "200 401" "$(curl -s -o /dev/null -w '%{http_code}' $wui/setup) $(curl -s -o /dev/null -w '%{http_code}' $wui/api/setup)"
check "setup: an unconfigured broker starts at the keys step, with every step open" "keys|keys network machine|" \
  "$(wnext)|$(wapi $wui/api/setup | jq -r '[.steps[].id] | join(" ")')|$(wdone)"
source .state/bao.env
wz_noop=$(wapi --data-urlencode store=op --data-urlencode OP_SERVICE_ACCOUNT_TOKEN=ops_MOCK-no-cli --data-urlencode VP_OP_VAULT=fixture-mock $wui/api/setup/store)
check "setup: choosing 1Password on a broker without the op CLI says to install it, and nothing is saved" "1 1 no" \
  "$(grep -c "isn't installed" <<<"$wz_noop") $(grep -c 'developer.1password.com/docs/cli' <<<"$wz_noop") $([[ -e $wz/.state/setup/stores.env ]] && echo yes || echo no)"
wz_pick=$(wapi --data-urlencode store=bws --data-urlencode BWS_ACCESS_TOKEN=0.fake-bws-machine-account --data-urlencode VP_BWS_PROJECT= $wui/api/setup/store)
check "setup: left empty, the Bitwarden project is looked up from the token; when it reaches two, the page asks which, by name, and nothing is saved" "VP_BWS_PROJECT fixture-mock,other-team no" \
  "$(jq -r '"\(.choose) \([.choices[].label] | join(","))"' <<<"$wz_pick") $([[ -e $wz/.state/setup/stores.env ]] && echo yes || echo no)"
check "setup: a store that doesn't connect is refused and nothing is saved" "400 no" \
  "$(wcode --data-urlencode store=vault --data-urlencode "VAULT_ADDR=$VAULT_ADDR" --data-urlencode VAULT_TOKEN=wrong-token --data-urlencode VP_VAULT_MOUNT=secret $wui/api/setup/store) $([[ -e $wz/.state/setup/stores.env ]] && echo yes || echo no)"
wz_conn=$(wapi --data-urlencode store=vault --data-urlencode "VAULT_ADDR=$VAULT_ADDR" --data-urlencode "VAULT_TOKEN=$VAULT_TOKEN" --data-urlencode VP_VAULT_MOUNT= $wui/api/setup/store)
check "setup: connecting Vault from the page checks it, finds its one KV mount from the token, then saves its settings privately on the broker" "vault 600 1 1" \
  "$(jq -r .store <<<"$wz_conn") $(stat -c %a "$wz/.state/setup/stores.env") $(grep -c "^VAULT_TOKEN=$VAULT_TOKEN$" "$wz/.state/setup/stores.env") $(grep -c '^VP_VAULT_MOUNT=secret$' "$wz/.state/setup/stores.env")"
wz_ref() { awk -F'\t' -v n="$1" '$1 == n {print $2}' "$wz/.state/secrets.tsv"; }
check "setup: connecting imports every key in the store at once, named from its path and field, as references; the keys step is done" \
  "3 vault:secret/fixture/openai#api_key vault:secret/fixture/openai#org vault:secret/fixture/team/stripe#secret_key network" \
  "$(jq '[.imported[] | select(. == "fixture-openai-api-key" or . == "fixture-openai-org" or . == "fixture-team-stripe-secret-key")] | length' <<<"$wz_conn") $(wz_ref fixture-openai-api-key) $(wz_ref fixture-openai-org) $(wz_ref fixture-team-stripe-secret-key) $(wnext)"
wstate=$(wapi $wui/api/setup)
check "setup: the page shows the connected store and its mount, never its token" "true secret  true 0" \
  "$(jq -r '.stores[] | select(.scheme == "vault") | "\(.connected) \(.fields[] | select(.key == "VP_VAULT_MOUNT") | .value) \(.fields[] | select(.key == "VAULT_TOKEN") | .value) \(.fields[] | select(.key == "VAULT_TOKEN") | .set)"' <<<"$wstate") $(grep -cF "$VAULT_TOKEN" <<<"$wstate")"
wz_restarts() { grep -c 'restarting the proxy' "$wz/.state/audit.log"; }
for _ in $(seq 40); do [[ $(wz_restarts) == 1 ]] && port_up 19392 && break; sleep 0.25; done
check "setup: saving again with the token left empty keeps the saved token, imports nothing twice, and doesn't restart the proxy" "vault 1 0 1" \
  "$(wapi --data-urlencode store=vault --data-urlencode "VAULT_ADDR=$VAULT_ADDR" --data-urlencode VP_VAULT_MOUNT=secret $wui/api/setup/store | jq -r '"\(.store) \(.imported | length)"' | awk '{print $1, "'"$(grep -c "^VAULT_TOKEN=$VAULT_TOKEN$" "$wz/.state/setup/stores.env")"'", $2}') $(sleep 1.5; wz_restarts)"
check "setup: the running broker lists the store's fields without a restart, each already added as a secret" "1" \
  "$(wapi $wui/api/op | jq '[.fields[] | select(.store == "vault" and (.name | test("fixture › openai")) and .secret != null)] | length > 0' | grep -c true)"
check "setup: the page has no way to type a key into the broker" "404" \
  "$(wcode --data-urlencode name=anthropic --data-urlencode value=MOCK-wizard-typed $wui/api/setup/paste)"
wz_later=wizard-later-$(openssl rand -hex 3)
"$VAULT_CLI" kv put -mount=secret "$wz_later" token=MOCK-bao-later >/dev/null
(cd "$wz" && "${wz_env[@]}" "$wz_vp" secret rm fixture-openai-org >/dev/null)
wz_again=$(cd "$wz" && "${wz_env[@]}" VAULT_ADDR="$VAULT_ADDR" VAULT_TOKEN="$VAULT_TOKEN" VP_VAULT_MOUNT=secret "$wz_vp" store import vault 2>&1)
check "setup: a key saved in the store later is imported by the next check; a secret the owner removed doesn't come back" \
  "1 vault:secret/$wz_later#token 0" \
  "$(grep -c '1 key(s) imported' <<<"$wz_again") $(wz_ref "$wz_later-token") $(grep -c '^fixture-openai-org' "$wz/.state/secrets.tsv")"
"$VAULT_CLI" kv metadata delete -mount=secret "$wz_later" >/dev/null
check "setup: the network step shows where machines reach the broker" "local http://127.0.0.1:19394" \
  "$(wapi $wui/api/setup | jq -r '"\(.network.kind) \(.network.address)"')"
check "setup: the network step is done once seen" "machine" "$(wapi -X POST $wui/api/setup/network >/dev/null; wnext)"
wm=$(wapi --data-urlencode name=wizard-laptop --data-urlencode address=127.0.0.1 $wui/api/setup/machine)
check "setup: adding the first machine gives its one-time install line" "wizard-laptop 1" \
  "$(jq -r .machine <<<"$wm") $(jq -r .install <<<"$wm" | grep -c "Bearer vpe_[0-9a-f]*' http://127.0.0.1:19394/v1/install")"
check "setup: the machine step offers the tailnet's unpaired Linux and Mac peers, online and tagged first, never the broker or a phone" \
  "wizard-box:100.101.102.105,fd7a:115c:a1e0::5:true:true wizard-mac:100.101.102.104:true:false wizard-nuc:100.101.102.106:false:false|1" \
  "$(wapi $wui/api/setup | jq -r '"\([.network.tailscale.peers[] | "\(.name):\(.ips | join(",")):\(.online):\(.tagged)"] | join(" "))|\(.network.tailscale.hidden)"')"
check "setup: the machine step's pairing line carries no code" "curl -sS 'http://127.0.0.1:19394/v1/install?pair' | sh|0" \
  "$(wapi $wui/api/setup | jq -r .network.pair)|$(wapi $wui/api/setup | grep -c vpe_)"
wapi --data-urlencode name=wizard-box --data-urlencode 'address=100.101.102.105,fd7a:115c:a1e0::5' $wui/api/setup/machine >/dev/null
check "setup: picking a tailnet peer pairs it at its tailnet addresses, and it leaves the list" "wizard-box	100.101.102.105,fd7a:115c:a1e0::5|0" \
  "$(cd "$wz" && "${wz_env[@]}" "$wz_vp" machine list | grep '^wizard-box' | cut -f1,2)|$(wapi $wui/api/setup | jq '[.network.tailscale.peers[] | select(.name == "wizard-box")] | length')"
(cd "$wz" && "${wz_env[@]}" VP_NO_RELOAD=1 "$wz_vp" machine rm wizard-box >/dev/null 2>&1)
check "setup: a second machine under the same name is refused" "409" "$(wcode --data-urlencode name=wizard-laptop $wui/api/setup/machine)"
check "setup: the machine step waits until the machine enrolls" "machine" "$(wnext)"
(cd / && "${wz_env[@]}" VP_TOKEN_FILE="$wz/machine-token" VP_CA="$wz/.state/ca/ca.crt" "$wz_vp" enroll "$(jq -r .install <<<"$wm" | grep -oE 'vpe_[0-9a-f]+')" >/dev/null 2>&1)
check "setup: once the machine enrolls, setup is done, with no request step" "|keys network machine" "$(wnext)|$(wdone)"
check "setup: the main page's state says setup is done too" "" "$(wapi $wui/api/state | jq -r .setup.next)"
wg=$(wapi -d secret=fixture-openai-api-key -d machine=wizard-laptop -d host=httpbin.org -d header=Authorization -d var=WIZARD_KEY -d 'path=/anything/wizard/*' $wui/api/grant)
check "setup: the page grants the store's key to the machine" "wizard-laptop" "$(jq -r .machine <<<"$wg")"
for _ in $(seq 20); do
  wz_out=$(cd / && "${wz_env[@]}" VP_TOKEN_FILE="$wz/machine-token" VP_CA="$wz/.state/ca/ca.crt" "$wz_vp" run -- sh -c 'curl -s -H "Authorization: $WIZARD_KEY" https://httpbin.org/anything/wizard/first' 2>/dev/null)
  [[ -n $wz_out ]] && break; sleep 0.5
done
check "setup: a request through vp after a grant arrives with the store's key swapped in, read with no broker.env entry" "MOCK-bao-openai-" \
  "$(jq -r '.received.Authorization | @base64d | @base64d' <<<"$wz_out" 2>/dev/null | cut -c1-16)"
wz_sync() { (cd "$wz" && "${wz_env[@]}" VAULT_ADDR="$VAULT_ADDR" VAULT_TOKEN="$VAULT_TOKEN" VP_VAULT_MOUNT=secret "$wz_vp" store import vault 2>&1); }
wz_gone=wizard-gone-$(openssl rand -hex 3) wz_idle=wizard-idle-$(openssl rand -hex 3)
"$VAULT_CLI" kv put -mount=secret "$wz_gone" token=MOCK-bao-gone >/dev/null
"$VAULT_CLI" kv put -mount=secret "$wz_idle" token=MOCK-bao-idle >/dev/null
wz_sync >/dev/null
wz_gid=$(wapi -d secret="$wz_gone-token" -d machine=wizard-laptop -d host=httpbin.org -d header=Authorization -d var=WIZARD_GONE $wui/api/grant | jq -r .id)
"$VAULT_CLI" kv metadata delete -mount=secret "$wz_gone" >/dev/null
"$VAULT_CLI" kv metadata delete -mount=secret "$wz_idle" >/dev/null
wz_sync >/dev/null
wz_missing() { wapi $wui/api/state | jq -r --arg n "$wz_gone-token" '.secrets[] | select(.name == $n) | if .missing > 0 then "missing \(.from)" else "ok" end'; }
check "setup: a key gone from the store while a grant uses it stays, marked missing on the owner page; a key no grant uses is removed" \
  "1 0 missing Vault" \
  "$(grep -c "^$wz_gone-token	" "$wz/.state/secrets.tsv") $(grep -c "^$wz_idle-token	" "$wz/.state/secrets.tsv") $(wz_missing)"
wz_refused=$(wapi -w ' %{http_code}' -d secret="$wz_gone-token" -d machine=wizard-laptop -d host=httpbin.org -d var=WIZARD_GONE2 $wui/api/grant)
check "setup: a missing secret can't be granted again, and the refusal says why" "1 400" \
  "$(grep -c 'is gone from Vault' <<<"$wz_refused") ${wz_refused##* }"
"$VAULT_CLI" kv put -mount=secret "$wz_gone" token=MOCK-bao-gone >/dev/null
wz_sync >/dev/null
check "setup: once the key is back in the store, the missing mark clears and nothing is imported twice" "ok 1" \
  "$(wz_missing) $(grep -c "vault:secret/$wz_gone#token$" "$wz/.state/secrets.tsv")"
"$VAULT_CLI" kv metadata delete -mount=secret "$wz_gone" >/dev/null
wz_sync >/dev/null
(cd "$wz" && "${wz_env[@]}" "$wz_vp" revoke "$wz_gid" >/dev/null 2>&1)
wz_sync >/dev/null
check "setup: once its last grant is revoked, the next sync removes the missing secret" "0 " \
  "$(grep -c "^$wz_gone-token	" "$wz/.state/secrets.tsv") $(wz_missing)"
wz_ent=wizard-entry-$(openssl rand -hex 3)
"$VAULT_CLI" kv put -mount=secret "$wz_ent" password=MOCK-bao-entry-pass >/dev/null
wz_sync >/dev/null
wz_eid=$(wapi -d secret="$wz_ent-password" -d machine=wizard-laptop -d host=httpbin.org -d header=Authorization -d var=WIZARD_ENTRY_PASS $wui/api/grant | jq -r .id)
"$VAULT_CLI" kv put -mount=secret "$wz_ent" password=MOCK-bao-entry-pass username=MOCK-bao-entry-user >/dev/null
wz_sync >/dev/null
wz_uvar=$(tr a-z- A-Z_ <<<"$wz_ent")_USERNAME
check "setup: a field added to an entry later is granted to the machine holding the entry, with its host, as its own variable" \
  "wizard-laptop httpbin.org $wz_uvar" \
  "$(wapi $wui/api/state | jq -r --arg s "$wz_ent-username" '.grants[] | select(.secret == $s and .state == "active") | "\(.machine) \(.host) \(.var)"')"
check "setup: the owner page shows the entry's fields as one entry, under its name" "2 1 $wz_ent" \
  "$(wapi $wui/api/state | jq -r --arg p "$wz_ent-" '[.secrets[] | select(.name | startswith($p))] | "\(length) \([.[].entry] | unique | length) \(.[0].title)"')"
for id in "$wz_eid" $(wapi $wui/api/state | jq -r --arg s "$wz_ent-username" '.grants[] | select(.secret == $s) | .id'); do
  (cd "$wz" && "${wz_env[@]}" "$wz_vp" revoke "$id" >/dev/null 2>&1)
done
"$VAULT_CLI" kv metadata delete -mount=secret "$wz_ent" >/dev/null
check "setup: re-running every step on a set-up broker keeps it set up" "|keys network machine" \
  "$(wapi -X POST $wui/api/setup/network >/dev/null; wnext)|$(wdone)"
check "setup: an installer-set store can't be changed from the page" "409" \
  "$(curl -s -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $ui_tok" --data-urlencode store=vault --data-urlencode "VAULT_ADDR=$VAULT_ADDR" --data-urlencode VAULT_TOKEN=x --data-urlencode VP_VAULT_MOUNT=secret $ui/api/setup/store)"
check "setup: connecting Bitwarden with its optional server URL left empty, as the page sends it, connects" "bws" \
  "$(wapi --data-urlencode store=bws --data-urlencode BWS_ACCESS_TOKEN=0.fake-bws-machine-account --data-urlencode VP_BWS_PROJECT=5f1c0a8e-1d2b-4c3d-8e4f-5a6b7c8d9e0f --data-urlencode BWS_SERVER_URL= $wui/api/setup/store | jq -r .store)"
check "setup: the page offers the token's Bitwarden projects for sign-in tokens" "VP_BWS_TOKENS_PROJECT fixture-mock,other-team" \
  "$(wapi $wui/api/setup | jq -r '.stores[] | select(.scheme == "bws") | "\(.tokens.key) \([.tokens.places[].label] | join(","))"')"
check "setup: a tokens project the token can't reach is refused, and nothing is saved" "400 0" \
  "$(wcode --data-urlencode store=bws --data-urlencode value=11111111-1d2b-4c3d-8e4f-5a6b7c8d9e0f $wui/api/setup/tokens) $(grep -c '^VP_BWS_TOKENS_PROJECT=' "$wz/.state/setup/stores.env")"
check "setup: sign-in tokens can go to another project, and the keys' project stays" \
  "VP_BWS_TOKENS_PROJECT=77777777-1d2b-4c3d-8e4f-5a6b7c8d9e0f VP_BWS_PROJECT=5f1c0a8e-1d2b-4c3d-8e4f-5a6b7c8d9e0f" \
  "$(wapi --data-urlencode store=bws --data-urlencode value=77777777-1d2b-4c3d-8e4f-5a6b7c8d9e0f $wui/api/setup/tokens >/dev/null; grep -h -e '^VP_BWS_TOKENS_PROJECT=' -e '^VP_BWS_PROJECT=' "$wz/.state/setup/stores.env" | sort -r | paste -sd' ')"
check "setup: no store token in the broker's log, the proxy log, the page or its answers" "0" \
  "$({ cat "$wz/serve.log" "$wz/.state"/*.log 2>/dev/null; wapi $wui/api/setup; wapi $wui/api/state; wapi $wui/api/op; curl -s $wui/setup $wui/setup.js; } | grep -cF -e "$VAULT_TOKEN")"
(cd "$wz" && "${wz_env[@]}" "$wz_vp" backup init >"$wz/bk.key" 2>/dev/null && "${wz_env[@]}" "$wz_vp" backup "$wz/bk.cms" 2>/dev/null)
(cd "$wz" && "${wz_env[@]}" VP_STATE="$wz/restored" VP_NO_RELOAD=1 "$wz_vp" restore "$wz/bk.cms" --key "$wz/bk.key" >/dev/null 2>&1)
check "setup: backups leave out the setup directory, so the tokens saved there stay on the broker" "yes no" \
  "$(grep -q '^fixture-openai-api-key	vault:' "$wz/restored/secrets.tsv" && echo yes || echo no) $([[ -e $wz/restored/setup ]] && echo yes || echo no)"
for p in "${wz_pids[@]}"; do kill -- -"$p" 2>/dev/null; done
