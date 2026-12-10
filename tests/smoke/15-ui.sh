check "ui: page served on loopback" "200" "$(curl -s -o /dev/null -w '%{http_code}' $ui/)"
check "ui: API refuses a missing or wrong token" "401 401" \
  "$(curl -s -o /dev/null -w '%{http_code}' $ui/api/state) $(curl -s -o /dev/null -w '%{http_code}' -H 'Authorization: Bearer nope' $ui/api/state)"
check "ui health: requires the owner token" "401 401" \
  "$(ucode $ui/api/health) $(ucode -H 'Authorization: Bearer nope' $ui/api/health)"
check "ui: refuses to bind an address the open network reaches" "1" \
  "$($vp serve --ui 0.0.0.0:19095 2>&1 | grep -c 'loopback or the broker')"
ph=$($vp grant mock-openai-key --machine local --host httpbin.org --path '/anything/openai/*' 2>/dev/null | cut -d= -f2)
id_ui=$($vp audit --grant "$ph" | awk -F'\t' 'NR == 2 {print $2}')
check "ui: a grant never used says 0" "0" "$(uapi $ui/api/state | jq --arg id "$id_ui" '.grants[] | select(.id == $id) | .used')"
before=$(date +%s)
call POST $url "$ph" >/dev/null
sleep 2
state_json=$(uapi $ui/api/state)
check "ui: last used, from the swap in the proxy log" "ok" "$(recent "$(jq --arg id "$id_ui" '.grants[] | select(.id == $id) | .used' <<<"$state_json")")"
check "ui: last seen for the machine that sent it" "ok" "$(recent "$(jq '.machines[] | select(.name == "local") | .seen' <<<"$state_json")")"
check "ui health: proxy up and reloaded, 1Password connected" "true true fixture-mock" \
  "$(jq -r '"\(.health.proxy.ok and .health.proxy.error == "") \(.health.op.connected) \(.health.op.vault)"' <<<"$state_json")"
before=$(date +%s)
uapi -d "grant=$id_ui" $ui/api/revoke >/dev/null
check "ui health: the page's revoke reloaded the proxy" "ok" "$(recent "$(uapi $ui/api/state | jq .health.proxy.reloaded)")"
ph=$($vp grant mock-openai-key --machine local --host httpbin.org --path '/anything/openai/*' 2>/dev/null | cut -d= -f2)
id_ui=$($vp audit --grant "$ph" | awk -F'\t' 'NR == 2 {print $2}')
call POST $url "$ph" >/dev/null
state_json=$(uapi $ui/api/state)
check "ui: state lists the grant, machines and secret names" "active local true" \
  "$(jq -r --arg id "$id_ui" '"\(.grants[] | select(.id == $id) | .state) \(.machines[0].name) \([.secrets[].name] | index("mock-openai-key") != null)"' <<<"$state_json")"
check "ui: state holds no placeholder, source or real value" "0" \
  "$(grep -cF -e ph_ -e 'file:' -e .state/vault -e "$real_openai" -e "$real_github" <<<"$state_json")"
check "ui: offers only the presets with a host, not AWS, Supabase or Jira (they stay CLI-only)" "$($vp providers | awk -F'\t' 'NR > 1 && $2 !~ /^\(/ && $6 !~ /\(saved\)$/ {print $1}' | paste -sd' ')|" \
  "$(jq -r '"\([.providers[].name] | join(" "))|\([.providers[] | select(.host == "")] | map(.name) | join(" "))"' <<<"$state_json")"
check "ui: refuses an AWS grant" "400 doesn't grant AWS keys" \
  "$(ucode -H "Authorization: Bearer $ui_tok" -d 'secret=mock-aws-key&machine=local&provider=aws&host=httpbin.org' $ui/api/grant) $(uapi -d 'secret=mock-aws-key&machine=local&provider=aws&host=httpbin.org' $ui/api/grant | jq -r .error | grep -o "doesn't grant AWS keys")"
check "ui: revoke of a grant" '{"revoked":1}' "$(uapi -d "grant=$id_ui" $ui/api/revoke)"
check "ui: revoked from the page, placeholder fails loudly" "403 credential_revoked" "$(denial $url "$ph")"
check "ui: audit filtered by grant" "issued swapped revoked rejected:revoked" \
  "$(uapi "$ui/api/audit?grant=$id_ui" | jq -r '.rows | reverse | .[].event' | uniq | paste -sd' ')"
ui_grant() { $vp grant mock-openai-key --machine local --host httpbin.org --path "/anything/$1/*" --var "SMOKE_${1^^}" 2>/dev/null | cut -d= -f2; }
ph_b1=$(ui_grant bulk1) ph_b2=$(ui_grant bulk2) ph_keep=$(ui_grant bulk3)
gid() { $vp audit --grant "$1" | awk -F'\t' 'NR == 2 {print $2}'; }
id_b1=$(gid "$ph_b1") id_b2=$(gid "$ph_b2") id_keep=$(gid "$ph_keep")
check "ui: bulk revoke of picked grants, skipping one already revoked" '{"revoked":2}' \
  "$(uapi -d "grant=$id_b1&grant=$id_ui&grant=$id_b2" $ui/api/revoke)"
check "ui: bulk revoked, each placeholder fails loudly" "403 credential_revoked|403 credential_revoked" \
  "$(denial $url "$ph_b1")|$(denial $url "$ph_b2")"
check "ui: bulk revoke leaves the grants not picked active" "active" \
  "$(uapi $ui/api/state | jq -r --arg id "$id_keep" '.grants[] | select(.id == $id) | .state')"
check "ui: bulk revoke with nothing active left is refused" "409" "$(ucode -H "Authorization: Bearer $ui_tok" -d "grant=$id_b1&grant=$id_b2" $ui/api/revoke)"
check "ui: grants and a machine in one revoke are refused" "400 active" \
  "$(ucode -H "Authorization: Bearer $ui_tok" -d "grant=$id_keep&machine=local" $ui/api/revoke) $(uapi $ui/api/state | jq -r --arg id "$id_keep" '.grants[] | select(.id == $id) | .state')"
$vp revoke "$ph_keep" >/dev/null
other_tok=$($vp machine add smoke-ui-vm 127.0.0.2 | enroll_other)
ph=$($vp grant mock-openai-key --machine smoke-ui-vm --host httpbin.org --path '/anything/openai/*' 2>/dev/null | cut -d= -f2)
before=$(date +%s)
curl -s -o /dev/null --interface 127.0.0.2 -u "vp:$other_tok" http://127.0.0.1:9094/v1/catalog
check "ui: a catalog call counts as seen" "ok" "$(recent "$(uapi $ui/api/state | jq '.machines[] | select(.name == "smoke-ui-vm") | .seen')")"
check "ui: a registered machine is refused, even with the token" "403" \
  "$(curl -s -o /dev/null -w '%{http_code}' --interface 127.0.0.2 -H "Authorization: Bearer $ui_tok" $ui/api/state)"
ph_s1=$($vp grant mock-github-token --machine local --host httpbin.org --path '/anything/github/*' 2>/dev/null | cut -d= -f2)
ph_s2=$($vp grant mock-github-token --machine smoke-ui-vm --var SMOKE_UI_GH --host httpbin.org 2>/dev/null | cut -d= -f2)
id_s1=$(gid "$ph_s1") id_s2=$(gid "$ph_s2")
check "ui: one secret revoked across two machines at once" '{"revoked":2}' "$(uapi -d "grant=$id_s1&grant=$id_s2" $ui/api/revoke)"
check "ui: across machines, both revoked and the local placeholder fails loudly" "revoked revoked|403 credential_revoked" \
  "$(uapi $ui/api/state | jq -r --arg a "$id_s1" --arg b "$id_s2" '[.grants[] | select(.id == $a or .id == $b) | .state] | join(" ")')|$(denial $url "$ph_s1")"
check "ui: revoke of a whole machine" '{"revoked":1}' "$(uapi -d machine=smoke-ui-vm $ui/api/revoke)"
check "ui: machine revoked from the page, placeholder fails loudly" "403 credential_revoked" "$(from_other "$ph")"
check "ui: audit filtered by machine, newest first" "rejected:revoked revoked issued" \
  "$(uapi "$ui/api/audit?machine=smoke-ui-vm" | jq -r '.rows[].event' | uniq | head -3 | paste -sd' ')"
check "ui: audit holds no placeholder or real value" "0" \
  "$(uapi $ui/api/audit | grep -cF -e ph_fixture -e "$ph" -e "$real_openai" -e "$real_github")"
$vp machine rm smoke-ui-vm >/dev/null
ph_out=$($vp grant mock-openai-key --machine local --host httpbin.org --path '/anything/ui-rules/*' --var SMOKE_UI_RULES 2>/dev/null | cut -d= -f2)
call POST https://httpbin.org/anything/elsewhere "$ph_out" >/dev/null
printf 'MOCK-ui-gone' >.state/vault/smoke-ui-gone
$vp secret add smoke-ui-gone "file:$PWD/.state/vault/smoke-ui-gone" >/dev/null
ph_gone=$($vp grant smoke-ui-gone --machine local --host httpbin.org --var SMOKE_UI_GONE --max-requests 3 2>/dev/null | cut -d= -f2)
rm -f .state/vault/smoke-ui-gone
$vp apply >/dev/null 2>&1
call GET https://httpbin.org/anything/gone "$ph_gone" >/dev/null
sleep 1
ui_reasons=$(uapi $ui/api/audit | jq -r '.rows[].event | select(startswith("rejected:")) | ltrimstr("rejected:")' | sort -u)
page_reasons=$(curl -s $ui/app.js | sed -n '/const why = {/,/}\[reason\]/p' | grep -oE '^ +[a-z_]+: \[' | tr -d ' :[' | sort -u)
check "ui activity: the audit has outside-rules and store-down blocks" "outside_rules store_unavailable" \
  "$(grep -xE 'outside_rules|store_unavailable' <<<"$ui_reasons" | paste -sd' ')"
check "ui activity: every block reason in the audit has its own sentence on the page" "" \
  "$(comm -23 <(echo "$ui_reasons") <(echo "$page_reasons") | paste -sd' ')"
machine_sort() {
  node -e "$(curl -s $ui/app.js | sed -n '/^function seen(m)/,/^let toastTimer/p')
const state = { now: 1000000, install: '' }, ago = () => '';
const ms = [
  { name: 'build-10', ips: ['100.64.0.10'], seen: 999000, token: 'enrolled', holds: 9 },
  { name: 'zeta', ips: ['fd7a:115c:a1e0::5'], seen: 0, token: 'enrolled', holds: 0 },
  { name: 'build-9', ips: ['100.64.0.9'], seen: 990000, token: 'enrolled', holds: 10 },
  { name: 'Alpha', ips: ['100.101.2.3'], seen: 999990, token: 'pending', holds: 2 },
  { name: 'Gw', ips: ['9.9.9.9'], seen: 900000, token: 'enrolled', holds: 2 },
];
const show = (sort) => sortMachines(ms, (m) => m.holds, sort).map((m) => m.name).join(' ');
const cycle = (key) => { const seen = []; let s = null; for (let i = 0; i < 3; i++) { s = nextSort(s, key); seen.push(s ? s.dir : 'default'); } return seen.join(','); };
console.log($1);"
}
check "ui machines: unsorted keeps the broker's order" "build-10 zeta build-9 Alpha Gw" "$(machine_sort 'show(null)')"
check "ui machines: names sort naturally, ignoring case, both ways" "Alpha build-9 build-10 Gw zeta|zeta Gw build-10 build-9 Alpha" \
  "$(machine_sort "show({ key: 'name', dir: 'ascending' }) + '|' + show({ key: 'name', dir: 'descending' })")"
check "ui machines: addresses sort by number, not text" "Gw build-9 build-10 Alpha zeta" "$(machine_sort "show({ key: 'address', dir: 'ascending' })")"
check "ui machines: holds sort numerically, ties by name" "build-9 build-10 Alpha Gw zeta|zeta Alpha Gw build-10 build-9" \
  "$(machine_sort "show({ key: 'holds', dir: 'descending' }) + '|' + show({ key: 'holds', dir: 'ascending' })")"
check "ui machines: last request by time, never used and waiting ones last both ways" "build-10 build-9 Gw Alpha zeta|Gw build-9 build-10 Alpha zeta" \
  "$(machine_sort "show({ key: 'seen', dir: 'descending' }) + '|' + show({ key: 'seen', dir: 'ascending' })")"
check "ui machines: a header click cycles its sort, then back to the broker's order" "ascending,descending,default descending,ascending,default" \
  "$(machine_sort "cycle('name') + ' ' + cycle('seen')")"
check "ui allowance: admission counts even when the later source read fails" "1" \
  "$(uapi $ui/api/state | jq --arg id "$(gid "$ph_gone")" '.budgets[$id].requests')"
$vp revoke "$ph_out" >/dev/null
$vp secret rm smoke-ui-gone >/dev/null
ph_limit=$($vp grant mock-openai-key --machine local --host httpbin.org --path '/anything/ui-limit/*' --var SMOKE_UI_LIMIT --rate 2/min --max-requests 1 2>/dev/null | cut -d= -f2)
id_limit=$(gid "$ph_limit")
call POST https://httpbin.org/anything/ui-limit/one "$ph_limit" >/dev/null
check "ui allowance: a grant at its limit refuses another call" "403 credential_max_requests" "$(denial https://httpbin.org/anything/ui-limit/two "$ph_limit")"
limit_state=$(uapi $ui/api/state | jq --arg id "$id_limit" '.budgets[$id]')
check "ui allowance: authoritative count, rolling window and configured limits" "true 1 1 1 2 true" \
  "$(jq -r '"\(.available) \(.requests) \(.max_requests) \(.window_requests) \(.rate) \(.retry_at > .as_of and .retry_at <= .as_of + 61)"' <<<"$limit_state")"
$vp apply >/dev/null
check "ui allowance: reload retains both use and counter generation" "same" \
  "$(test "$(uapi $ui/api/state | jq -c --arg id "$id_limit" '.budgets[$id] | [.requests,.window_requests,.generation]')" = "$(jq -c '[.requests,.window_requests,.generation]' <<<"$limit_state")" && echo same)"
check "ui usage: real proxy denials and swaps counted separately from allowance admissions" "1 1" \
  "$(uapi $ui/api/audit | jq -r --arg id "$id_limit" '[.usage.grants[] | select(.grant == $id)] | "\(map(.swapped) | add) \(map(.rejected) | add)"')"
check "ui activity: count-limit denial appears in the timeline" "rejected:max_requests" \
  "$(uapi "$ui/api/audit?grant=$id_limit" | jq -r '.rows[0].event')"
$vp revoke "$ph_limit" >/dev/null
check "ui allowance: management snapshot requires authentication and refuses writes" "401 405" \
  "$(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:9092/v1/budgets) $(curl -s -X POST -H "Authorization: Bearer $(cat .state/mgmt-token)" -o /dev/null -w '%{http_code}' http://127.0.0.1:9092/v1/budgets)"
dual_a=$($vp grant mock-github-token --machine local --host httpbin.org --path '/anything/ui-dual/*' --header X-First --var UI_FIRST 2>/dev/null | cut -d= -f2)
dual_b=$($vp grant mock-openai-key --machine local --host httpbin.org --path '/anything/ui-dual/*' --header X-Second --var UI_SECOND 2>/dev/null | cut -d= -f2)
before_usage=$(uapi $ui/api/audit | jq '[.usage.machines[] | select(.machine == "local") | .swapped] | add')
$vp run -- curl -s -H "X-First: $dual_a" -H "X-Second: $dual_b" -o /dev/null https://httpbin.org/anything/ui-dual/one
check "ui usage: two actual grant swaps count as one machine request" "1 1 1" \
  "$(uapi $ui/api/audit | jq -r --arg a "$(gid "$dual_a")" --arg b "$(gid "$dual_b")" --argjson before "$before_usage" '.usage | "\(([.machines[] | select(.machine == "local") | .swapped] | add) - $before) \([.grants[] | select(.grant == $a) | .swapped] | add) \([.grants[] | select(.grant == $b) | .swapped] | add)"')"
$vp revoke "$dual_a" >/dev/null
$vp revoke "$dual_b" >/dev/null
python3 smoke/usage.py || fail=1
bad=$($vp grant mock-openai-key --machine local --var SMOKE_UI_BAD --host httpbin.org --path '/anything/ui-bad/*' 2>/dev/null | cut -d= -f2)
rv=$(ui_grant reload)
sed -i 's|\t/anything/ui-bad/\*\t|\tui-bad\t|' .state/grants.tsv
uapi -d "grant=$(gid "$rv")" $ui/api/revoke >/dev/null
check "ui health: refused config exposes the paused fallback as a state" "paused false" \
  "$(uapi $ui/api/health | jq -r '"\(.proxy.state) \(.proxy.ok)"')"
rm -f .state/run-not-started
check "ui health: failed activation starts no new run" "1 no" \
  "$($vp run -- touch .state/run-not-started 2>&1 | grep -c 'could not activate this run session') $([[ -e .state/run-not-started ]] && echo yes || echo no)"
paused_out=$(curl -s --cacert .state/ca/ca.crt -x http://127.0.0.1:8080 --proxy-user "vp:$(tr -d '\n' <.state/machine-token)" \
  -X POST -H 'Authorization: Bearer ph_fixture_openai_7f3a9c4e8b21d605' -w '\n%{http_code}' "$url")
check "ui health: paused fallback refuses existing machine clients" "403 credential_paused" \
  "${paused_out##*$'\n'} $(jq -r .error <<<"${paused_out%$'\n'*}")"
$vp revoke "$bad" >/dev/null
sleep 3
check "ui health: fixing the config restores the live state" "live true" \
  "$(uapi $ui/api/health | jq -r '"\(.proxy.state) \(.proxy.ok)"')"
rv=$(ui_grant saved)
VP_MGMT=127.0.0.1:1 VP_OUT=.state/ui-saved.yaml $vp serve --interval 3600 --ui 127.0.0.1:19095 2>/dev/null &
ui_saved_pid=$!
for _ in $(seq 50); do curl -s -o /dev/null http://127.0.0.1:19095/ && break; sleep 0.1; done
uapi -d "grant=$(gid "$rv")" http://127.0.0.1:19095/api/revoke >/dev/null
check "ui health: a failed reload without fallback is saved, not live or paused" "saved_not_live false" \
  "$(uapi http://127.0.0.1:19095/api/health | jq -r '"\(.proxy.state) \(.proxy.ok)"')"
kill "$ui_saved_pid"; wait "$ui_saved_pid" 2>/dev/null
rm -f .state/ui-saved.yaml
rs=$PWD/.state/ui-restart rs_vp=$PWD/$vp
rm -rf "$rs" && mkdir -p "$rs/.state" && chmod 700 "$rs" "$rs/.state"
printf 'VP_OP_VAULT=fixture-mock\n' >"$rs/broker.env"
rs_env=(env -u VP_OWNER VP_STATE="$rs/.state" VP_MGMT=127.0.0.1:1 VP_BROKER_ENV="$rs/broker.env")
(cd "$rs" && exec "${rs_env[@]}" setsid bash -c 'while :; do echo up >>proxy.starts; "$0" supervise proxy -- sleep 600; done' "$rs_vp" >proxy.log 2>&1) &
rs_proxy=$!
(cd "$rs" && exec "${rs_env[@]}" setsid bash -c 'while :; do echo up >>serve.starts; "$0" serve --ui 127.0.0.1:19595 --interval 3600; done' "$rs_vp" >serve.log 2>&1) &
rs_serve=$!
rui=http://127.0.0.1:19595
for _ in $(seq 60); do curl -s -o /dev/null $rui/ && [[ -s $rs/.state/ui-token ]] && break; sleep 0.25; done
rapi() { curl -s -H "Authorization: Bearer $(cat "$rs/.state/ui-token")" "$@"; }
rs_started=$(rapi $rui/api/state | jq .broker.started)
check "ui restart: the broker says when broker.env changed after it started" "false true" \
  "$(rapi $rui/api/state | jq .broker.settings_changed) $(touch "$rs/broker.env"; rapi $rui/api/state | jq .broker.settings_changed)"
check "ui restart: restarting needs the owner" "401" "$(curl -s -o /dev/null -w '%{http_code}' -X POST $rui/api/restart)"
check "ui restart: the owner page asks for a restart" "200" "$(rapi -o /dev/null -w '%{http_code}' -X POST $rui/api/restart)"
for _ in $(seq 40); do [[ $(wc -l <"$rs/serve.starts") == 2 && $(wc -l <"$rs/proxy.starts") == 2 ]] && curl -s -o /dev/null $rui/ && break; sleep 0.25; done
rs_after=$(rapi $rui/api/state)
check "ui restart: vp serve exits and the proxy's supervisor stops it and exits, so their services start both again" "2 2 new false" \
  "$(wc -l <"$rs/serve.starts") $(wc -l <"$rs/proxy.starts") $([[ $(jq .broker.started <<<"$rs_after") -gt $rs_started ]] && echo new || echo same) $(jq .broker.settings_changed <<<"$rs_after")"
check "ui restart: vp audit and the Activity tab record it and who asked" "restarted	from the owner page by the owner token|restarted" \
  "$("${rs_env[@]}" "$rs_vp" audit 2>/dev/null | awk -F'\t' '$4 == "restarted" {print $4 "\t" $5}')|$(rapi $rui/api/audit | jq -r '.rows[] | select(.event == "restarted") | .event')"
for p in $rs_proxy $rs_serve; do kill -- -"$p" 2>/dev/null; done
