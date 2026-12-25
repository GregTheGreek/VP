revoke_smoke_local
ph=$($vp grant mock-openai-key --machine local --host httpbin.org --path '/anything/openai/*' 2>/dev/null | cut -d= -f2)
check "vp grant: new random placeholder is swapped" "Bearer $real_openai" "$(call POST $url "$ph")"
check "vp env: the machine gets its placeholder" "MOCK_OPENAI_KEY=$ph" "$($vp env local | grep '^MOCK_OPENAI_KEY=')"
ph2=$($vp grant mock-openai-key --machine local --host httpbin.org --path '/anything/openai/*' 2>/tmp/vp-dup.err | cut -d= -f2)
check "vp grant: a second grant for a variable on a machine revokes the one it replaces, and says so" "1" \
  "$(grep -c "revoked grant $(rules_id "$ph"): this grant replaces it for MOCK_OPENAI_KEY on machine local" /tmp/vp-dup.err)"
check "vp grant: the replaced placeholder stops working at once" "403 credential_revoked" "$(denial $url "$ph")"
check "vp env and vp run agree: one line, the newest" "MOCK_OPENAI_KEY=$ph2|$ph2" \
  "$($vp env local | grep '^MOCK_OPENAI_KEY=' | paste -sd' ')|$(cd / && VP_CA="$here/.state/ca/ca.crt" "$here/$vp" run -- printenv MOCK_OPENAI_KEY 2>/dev/null)"
ph=$ph2
check "vp grant: the replacing placeholder is swapped" "Bearer $real_openai" "$(call POST $url "$ph")"
check "vp grant: no per-agent labels, grants are per machine" "unknown flag --agent" \
  "$($vp grant mock-github-token --machine local --agent x --host httpbin.org 2>&1 | grep -o 'unknown flag --agent')"
n=$(wc -l <.state/grants.tsv)
check "vp grant: wildcard hosts rejected, nothing stored" "5 rejected, $n grants" "$(
  r=0; for h in '*' '*.github.com' 'api.github.*' 'api.githu?.com' 'api.github.co[m]'; do
    [[ $($vp grant mock-openai-key --machine local --host "$h" 2>&1) == *'wildcards are not allowed'* ]] && r=$((r+1)); done
  echo "$r rejected, $(wc -l <.state/grants.tsv) grants")"
check "vp grant: wildcard never reaches the proxy config" "0" "$(grep -c 'api.github\.\*\|"\*' .state/iron-proxy.yaml)"
call POST https://httpbin.org/anything/elsewhere "$ph" >/dev/null
$vp revoke "$ph" >/dev/null
check "vp revoke: placeholder fails loudly" "403 credential_revoked" "$(denial $url "$ph")"
check "vp revoke: the denial links to granting it again" "Grant it again: $VP_UI_URL/grant?machine=local&secret=mock-openai-key" \
  "$(denial_msg $url "$ph" | grep -o 'Grant it again: .*')"
check "vp revoke: without VP_UI_URL, the denial asks as before" "1" \
  "$(env -u VP_UI_URL VP_NO_RELOAD=1 VP_OUT=/tmp/smoke-nolink.yaml $vp apply >/dev/null 2>&1; grep -c "was revoked at .* Ask the owner for a new grant.\"" /tmp/smoke-nolink.yaml | sed 's/^[1-9][0-9]*$/1/')"
held() { python3 -I -c 'import fcntl, subprocess, sys; f = open(sys.argv[1], "a"); fcntl.flock(f, fcntl.LOCK_EX); sys.exit(subprocess.run(sys.argv[2:]).returncode)' .state/.lock "$@"; }
check "vp apply: waits for the state lock, and the unit's render-only form (VP_NO_RELOAD, as vp update restarts it under the lock) does not" "124 0" \
  "$(held timeout 3 $vp apply --no-reload >/dev/null 2>&1; echo -n $?) $(held env VP_NO_RELOAD=1 VP_OUT=/tmp/smoke-held.yaml timeout 10 $vp apply >/dev/null 2>&1; echo $?)"
denial "https://httpbin.org/anything/openai/$ph" "$ph" >/dev/null
ph_revoked=$ph
ph=$($vp grant mock-openai-key --machine local --host httpbin.org --path '/anything/openai/*' --ttl 4s 2>/dev/null | cut -d= -f2)
check "vp grant --ttl: swapped while live" "Bearer $real_openai" "$(call POST $url "$ph")"
sleep 6
check "vp serve: expired placeholder fails loudly" "403 credential_expired" "$(denial $url "$ph")"
check "vp serve: the expired denial links to granting it again" "Grant it again: $VP_UI_URL/grant?machine=local&secret=mock-openai-key" \
  "$(denial_msg $url "$ph" | grep -o 'Grant it again: .*')"
ph_expired=$ph
ph=$($vp grant mock-openai-key --machine local --host httpbin.org --path '/anything/openai/*' --ttl 3s 2>/dev/null | cut -d= -f2)
serve_pid=$(pgrep -f 'vp serve --listen' | head -1)
kill -STOP "$serve_pid"
sleep 5
check "proxy: ends a grant on time itself: expired grant refused with vp serve stopped, nothing reloading" "credential_expired" \
  "$(curl -s -x "http://vp:$(tr -d '\n' <.state/machine-token)@127.0.0.1:8080" --cacert .state/ca/ca.crt -X POST -H "Authorization: Bearer $ph" $url | jq -r .error)"
kill -CONT "$serve_pid"
check "vp grant: a control character in a field (iron-proxy's YAML would refuse it and stop reloads, so revocations) is refused, and nothing is stored" "1 0" \
  "$($vp grant mock-openai-key --machine local --host httpbin.org --var $'A\x7fB' >/dev/null 2>&1; echo $?) $(grep -c $'\x7f' .state/grants.tsv)"
ph=$($vp grant mock-openai-key --machine local --host httpbin.org --path "/anything/openai/x$(printf '\xef\xbf\xbe')/*" 2>/dev/null | cut -d= -f2)
check "vp grant: a character YAML forbids is escaped, and the proxy still reloads" "escaped 0" \
  "$(grep -q 'x\\ufffe' .state/iron-proxy.yaml && echo escaped) $($vp revoke "$ph" >/dev/null 2>&1; echo $?)"
check "vp: fixture grants untouched" "Bearer $real_openai" "$(call POST $url ph_fixture_openai_7f3a9c4e8b21d605)"
revoke_smoke_local

check "binding: placeholder rejected from another machine" "403 credential_wrong_machine" "$(from_other ph_fixture_openai_7f3a9c4e8b21d605)"
$vp machine rm smoke-other >/dev/null 2>&1
added=$($vp machine add smoke-other 127.0.0.2)
code=$(grep -m1 -oE 'vpe_[0-9a-f]+' <<<"$added")
check "enroll: vp machine add prints a one-time code and the installer line" "1 1" \
  "$(grep -c "Authorization: Bearer $code' http://127.0.0.1:9094/v1/install | sh" <<<"$added") $(grep -c 'enrollment pending' <<<"$($vp machine list | grep '^smoke-other')")"
check "enroll: the broker keeps only the code's hash" "0 1" \
  "$(grep -c "$code" .state/machines.tsv) $(grep -c "enroll:$(printf %s "$code" | sha256sum | cut -c1-64):" .state/machines.tsv)"
check "enroll: before enrolling, the address alone gets nothing" "401 127.0.0.2 is machine smoke-other, but the" "$(env_status)"
check "enroll: the code is no token: it only enrolls" "401 1" \
  "$(env_status "$code" | cut -d' ' -f1) $(curl -s --interface 127.0.0.2 -H "Authorization: Bearer $code" http://127.0.0.1:9094/v1/env | grep -c 'which only enrolls')"
check "enroll: the code from another address is refused" "403" \
  "$(curl -s -o /dev/null -w '%{http_code}' -X POST -H "Authorization: Bearer $code" http://127.0.0.1:9094/v1/enroll)"
other_tok=$(enroll_other <<<"$code")
check "enroll: the handshake gives the machine its own token" "vpm_ 68" "${other_tok:0:4} ${#other_tok}"
check "enroll: the broker keeps only the token's hash" "0 1 token" \
  "$(grep -c "$other_tok" .state/machines.tsv) $(grep -c "$(printf %s "$other_tok" | sha256sum | cut -c1-64)" .state/machines.tsv) $($vp machine list | awk -F'\t' '$1 == "smoke-other" {print $3}')"
check "enroll: a code works once" "401" \
  "$(curl -s -o /dev/null -w '%{http_code}' --interface 127.0.0.2 -X POST -H "Authorization: Bearer $code" http://127.0.0.1:9094/v1/enroll)"
$vp machine rm smoke-race >/dev/null 2>&1
race_code=$($vp machine add smoke-race 127.0.0.3 | grep -m1 -oE 'vpe_[0-9a-f]+')
race_pids=()
for i in 1 2 3 4 5; do
  curl -s --interface 127.0.0.3 -X POST -H "Authorization: Bearer $race_code" http://127.0.0.1:9094/v1/enroll -o .state/race.$i &
  race_pids+=($!)
done
wait "${race_pids[@]}"
check "enroll: one code spent five times at once gives exactly one token" "1" "$(cat .state/race.* | grep -c '^token	vpm_')"
rm -f .state/race.*; $vp machine rm smoke-race >/dev/null
ph=$($vp grant mock-openai-key --machine smoke-other --host httpbin.org --path '/anything/openai/*' 2>/dev/null | cut -d= -f2)
check "enroll: the proxy binds the machine's grant to the token's hash" "1" \
  "$(grep -c "allow_client_sha256: \"$(printf %s "$other_tok" | sha256sum | cut -c1-64)\"" .state/iron-proxy.yaml)"
check "binding: placeholder works from its own machine with its token" "200 Bearer $real_openai" "$(from_other "$ph")"
check "binding: same placeholder rejected from this machine" "403 credential_wrong_machine" "$(denial $url "$ph")"
check "token: stolen placeholder, right address, no token (a program skipping vp run's proxy URL)" "403 credential_no_client_credential" "$(from_other "$ph" '')"
basic_other() {
  local proxy=http://127.0.0.1:8080
  [[ -n $2 ]] && proxy=http://vp:$2@127.0.0.1:8080
  $vp run -- curl -s --interface 127.0.0.2 -x "$proxy" -u "x:$1" -X POST -w '\n%{http_code}' $url |
    { out=$(cat); echo "${out##*$'\n'} $(jq -r '.error // (.received.Authorization | values | @base64d | @base64d)' <<<"${out%$'\n'*}")"; }
}
check "token: stolen placeholder as Basic auth, right address, no token" "403 credential_no_client_credential" "$(basic_other "$ph" '')"
check "binding: another machine's placeholder as Basic auth is rejected here" "403 credential_wrong_machine" "$(basic_other ph_fixture_openai_7f3a9c4e8b21d605 "$other_tok")"
check "token: stolen placeholder, right address, another machine's token" "403 credential_no_client_credential" \
  "$(from_other "$ph" "$(tr -d '\n' <.state/machine-token)")"
check "token: stolen placeholder, right address, a made-up token" "403 credential_no_client_credential" "$(from_other "$ph" vpm_0000)"
check "token: placeholder and token both copied to another machine" "credential_wrong_machine" \
  "$($vp run -- curl -s -x "http://vp:$other_tok@127.0.0.1:8080" -X POST -H "Authorization: Bearer $ph" $url | jq -r .error)"
carried() {
  local addr=$1 tok=$2 proxy=http://127.0.0.1:8080 out auth; shift 2
  [[ -n $tok ]] && proxy=http://vp:$tok@127.0.0.1:8080
  for _ in 1 2 3 4; do
    out=$(curl -s --cacert .state/ca/ca.crt --interface "$addr" -x "$proxy" -w '\n%{http_code}' "$@")
    [[ ${out##*$'\n'} == 429 ]] || break
    sleep 3
  done
  out=${out%$'\n'*}
  auth=$(jq -r '.error // (.received.Authorization | values | @base64d | @base64d) // "none"' <<<"$out" 2>/dev/null)
  [[ $auth == [Bb][Aa][Ss][Ii][Cc]\ * ]] && auth=$(base64 -d <<<"${auth##* }" 2>/dev/null)
  echo "${auth//$real_openai/REAL}"
}
b64() { printf %s "$1" | base64 -w0; }
check "F1: Basic, from another machine, gets no real value" "credential_wrong_machine" "$(carried 127.0.0.1 '' -u "x:$ph" $url)"
check "F1: Basic, right address, no token" "credential_no_client_credential" "$(carried 127.0.0.2 '' -u "x:$ph" $url)"
check "F1: Basic, right address and token, swaps" "x:REAL" "$(carried 127.0.0.2 "$other_tok" -u "x:$ph" $url)"
check "F1: Basic over plain HTTP, from another machine" "credential_wrong_machine" \
  "$(carried 127.0.0.1 '' -u "x:$ph" http://httpbin.org/anything/openai/v1)"
check "F1: lowercase scheme and header, unpadded, url-safe, in another header" \
  "credential_wrong_machine credential_wrong_machine credential_wrong_machine credential_wrong_machine" \
  "$(carried 127.0.0.1 '' -H "authorization: basic $(b64 "x:$ph")" $url) $(carried 127.0.0.1 '' -H "Authorization: Basic $(b64 "x:$ph" | tr -d =)" $url) $(carried 127.0.0.1 '' -H "Authorization: Basic $(b64 "x:$ph" | tr '+/' '-_')" $url) $(carried 127.0.0.1 '' -H "X-Api-Key: Basic $(b64 "x:$ph")" $url)"
check "F1: second Authorization header, percent-encoded query" "credential_wrong_machine credential_wrong_machine" \
  "$(carried 127.0.0.1 '' -H 'Authorization: Bearer junk' -H "Authorization: Basic $(b64 "x:$ph")" $url) $(carried 127.0.0.1 '' "$url?k=%70%68%5f${ph#ph_}")"
check "F1: own approved placeholder plus a stolen one, with own token: the stolen one stays bound to its machine" "credential_wrong_machine" \
  "$(carried 127.0.0.1 "$(tr -d '\n' <.state/machine-token)" -H 'X-Own: ph_fixture_openai_7f3a9c4e8b21d605' -H "Authorization: Bearer $ph" $url)"
check "token: copied token refused by the broker from another address" "403 127.0.0.1 is not an address of" \
  "$(env_status "$other_tok" 127.0.0.1)"
check "token: the proxy never sends the token upstream" "null 0" \
  "$($vp run -- curl -s -x "http://vp:$other_tok@127.0.0.1:8080" --interface 127.0.0.2 -X POST -H "Authorization: Bearer $ph" $url | jq -r '.received["Proxy-Authorization"] | if . then @base64d | @base64d else . end') $(grep -cF "$other_tok" .state/audit.log)"
check "token: vp run gives the child session URLs, not the parent credential" "1 1 0" \
  "$($vp run -- sh -c 'echo "$HTTPS_PROXY" | grep -c "^http://vp:vpr_[0-9a-f]*@127.0.0.1:8080$"; echo "$VP_CATALOG" | grep -c "^http://vp:vpr_"; env | grep -c "^VP_TOKEN="' | paste -sd' ')"
check "binding: broker gives another machine only its own grants" "0 200" \
  "$(curl -s --interface 127.0.0.2 -H "Authorization: Bearer $other_tok" "http://127.0.0.1:9094/v1/env?release=WEBHOOK_SECRET" | grep -c -e WEBHOOK_SECRET -e ph_fixture_) $(env_status "$other_tok" | cut -d' ' -f1)"
$vp revoke --machine smoke-other >/dev/null
check "binding: vp revoke --machine kills the machine's grants" "403 credential_revoked" "$(from_other "$ph")"
check "revoke: vp revoke --machine also revokes its token" "403 machine smoke-other's token was revoked; the" "$(env_status "$other_tok")"
check "revoke: listed as revoked" "token revoked" "$($vp machine list | awk -F'\t' '$1 == "smoke-other" {print $3}')"
check "revoke: a second vp revoke --machine has nothing left to revoke" "1" "$($vp revoke --machine smoke-other 2>&1 | grep -c 'no matching active grant or machine token')"
old_tok=$other_tok
other_tok=$($vp machine token smoke-other | enroll_other)
check "re-enroll: vp machine token gives a new code, and a new token" "vpm_ new" "${other_tok:0:4} $([[ $other_tok != "$old_tok" ]] && echo new)"
check "re-enroll: the new token reaches the broker, the old one doesn't" "200 machine smoke-other|401 127.0.0.2 is machine smoke-other, but the" \
  "$(env_status "$other_tok")|$(env_status "$old_tok")"
ph=$($vp grant mock-openai-key --machine smoke-other --host httpbin.org --path '/anything/openai/*' 2>/dev/null | cut -d= -f2)
check "re-enroll: a new grant works with the new token" "200 Bearer $real_openai" "$(from_other "$ph")"
check "re-enroll: and not with the old one" "403 credential_no_client_credential" "$(from_other "$ph" "$old_tok")"
sed -i 's/^\(smoke-other\t127.0.0.2\)\t.*/\1/' .state/machines.tsv && $vp apply >/dev/null
check "upgrade: a machine without a token still works by address" "200 machine smoke-other|200 Bearer $real_openai|address only" \
  "$(env_status)|$(from_other "$ph" '')|$($vp machine list | awk -F'\t' '$1 == "smoke-other" {print $3}' | cut -c1-12)"
other_tok=$($vp machine token smoke-other | enroll_other)
check "upgrade: once enrolled, the token is required" "401 127.0.0.2 is machine smoke-other, but the|200 machine smoke-other|403 credential_no_client_credential|200 Bearer $real_openai" \
  "$(env_status)|$(env_status "$other_tok")|$(from_other "$ph" '')|$(from_other "$ph")"
$vp revoke "$ph" >/dev/null
ph=$($vp grant mock-openai-key --machine smoke-other --host httpbin.org --path '/anything/openai/*' 2>/dev/null | cut -d= -f2)
from_other "$ph" >/dev/null
denial $url "$ph" >/dev/null
$vp revoke --machine smoke-other >/dev/null
from_other "$ph" >/dev/null

check "tunnel: opened before the machine's first grant, it serves that grant; after the token rotates it cannot, and a fresh tunnel can" \
  "Bearer $real_openai|credential_no_client_credential|Bearer $real_openai" "$(python3 probes/retained-tunnel.py)"
sleep 1
check "vp audit: issue, swap, unmatched path, revoke, rejections" \
  "issued@local swapped@local rejected:outside_rules@local revoked@local rejected:revoked@local" "$(timeline "$ph_revoked")"
check "vp audit: expiry and the rejection after it" \
  "issued@local swapped@local expired@local rejected:expired@local" "$(timeline "$ph_expired")"
check "vp audit: requests attributed to the calling machine" \
  "issued@smoke-other swapped@smoke-other rejected:wrong_machine@local revoked@smoke-other rejected:revoked@smoke-other" "$(timeline "$ph")"
check "vp audit: no placeholder or real value in the timeline" \
  "0" "$($vp audit | grep -cF -e ph_fixture -e "$ph" -e "$ph_revoked" -e "$ph_expired" -e "$real_openai" -e "$real_github")"
id_webhook=$($vp list | awk -F'\t' '$2 == "local" && $4 == "WEBHOOK_SECRET" && $8 !~ /^(revoked|expired)$/ {print $1}')
check "vp audit: passthrough releases to vp run are logged" \
  "released@local mock-webhook-secret as WEBHOOK_SECRET" \
  "$($vp audit --grant "$id_webhook" | awk -F'\t' '$4 == "released" {print $4"@"$3, $5}' | tail -1)"
check "vp audit: passthrough value never logged" "0" \
  "$(cat .state/events.tsv <($vp audit) | grep -cF "$real_webhook")"
check "proxy log: no placeholder or real value (this run)" \
  "0" "$(tail -n +$((log_start + 1)) .state/audit.log | grep -cF -e ph_ -e "$real_openai" -e "$real_github")"
$vp machine rm smoke-other >/dev/null
check "binding: broker refuses an unregistered address, and the removed machine's token" "403 127.0.0.2 is not a registered machine." "$(env_status "$other_tok")"
$vp machine add smoke-removed 127.0.0.2 >/dev/null
ph_removed=$($vp grant mock-openai-key --machine smoke-removed --host httpbin.org 2>/dev/null | cut -d= -f2)
id_removed=$(rules_id "$ph_removed")
$vp machine rm smoke-removed >/dev/null

revoke_smoke_local
budget_bad=0
for args in '--rate 0/min' '--rate 3/hour' '--rate +2/min' '--max-requests 0' '--max-requests 18446744073709551616' '--mode passthrough --rate 1/min'; do
  $vp grant mock-openai-key --machine local --host httpbin.org $args >/dev/null 2>&1 || budget_bad=$((budget_bad + 1))
done
check "budgets: zero, malformed, overflowing and passthrough limits are refused" "6" "$budget_bad"
budget_ph=$($vp grant mock-openai-key --machine local --var BUDGET_KEY --host httpbin.org --method POST --path '/anything/budget/*' --rate 3/min --max-requests 5 2>/dev/null | cut -d= -f2)
budget_id=$(rules_id "$budget_ph")
check "budgets: configured limits round-trip without broadening rules" "3 5 POST /anything/budget/*" \
  "$($vp list --json | jq -r --arg id "$budget_id" '.grants[] | select(.grant_id == $id) | "\(.rate) \(.max_requests) \(.rules[0].methods | join(",")) \(.rules[0].paths | join(","))"')"
budget_request() {
  local out
  out=$(curl -s --cacert .state/ca/ca.crt -x "http://vp:$(cat .state/machine-token)@127.0.0.1:8080" \
    -X "${3:-POST}" -H "Authorization: Bearer $1" -w '\n%{http_code}' "https://httpbin.org${2:-/anything/budget/x}")
  if [[ ${out##*$'\n'} == 200 ]]; then echo 200; else jq -er '.error' <<<"${out%$'\n'*}" 2>/dev/null || echo "HTTP ${out##*$'\n'}"; fi
}
check "budgets: outside-rules attempts do not spend allowance" "credential_outside_rules 200" \
  "$(budget_request "$budget_ph" /anything/no-budget) $(budget_request "$budget_ph")"
serve_pid=$(pgrep -f 'vp serve --listen' | head -1)
stop_unlocked .state/.lock "$serve_pid"
trap 'kill -CONT "$serve_pid" 2>/dev/null' EXIT
cp .state/iron-proxy.yaml .state/budget-candidate.yaml
sed -i '/budget_key:/d' .state/iron-proxy.yaml
printf '\nmcp:\n  servers:\n    - name: invalid-without-rules\n' >>.state/iron-proxy.yaml
check "budgets: a late candidate validation failure is rejected" "422" \
  "$(curl -s -o /dev/null -w '%{http_code}' -X POST -H "Authorization: Bearer $(cat .state/mgmt-token)" http://127.0.0.1:9092/v1/reload)"
mv .state/budget-candidate.yaml .state/iron-proxy.yaml
check "budgets: rejected candidate leaves the active allowance untouched" "200" "$(budget_request "$budget_ph")"
bad=$($vp grant mock-openai-key --machine local --var BUDGET_BAD --host httpbin.org --path '/anything/budget-bad/*' 2>/dev/null | cut -d= -f2)
sed -i 's|\t/anything/budget-bad/\*\t|\tbudget-bad\t|' .state/grants.tsv
out=$($vp apply 2>&1)
check "budgets: invalid config activates paused fallback" "1 credential_paused" \
  "$(grep -c 'every grant is paused' <<<"$out") $(budget_request "$budget_ph")"
$vp revoke "$bad" >/dev/null
check "budgets: fallback recovery retains the last rate slot, then denies" "200 credential_rate_limited" \
  "$(budget_request "$budget_ph") $(budget_request "$budget_ph")"
$vp apply >/dev/null
check "budgets: ordinary reload does not refill the rate window" "credential_rate_limited" "$(budget_request "$budget_ph")"
if [[ ${VP_SMOKE_NO_MINUTE_WAIT:-} == 1 ]]; then
  echo "SKIP  budgets: rate window recovery and the exhausted lifetime allowance (VP_SMOKE_NO_MINUTE_WAIT=1: needs a 61-second wait)"
  budget_denials="rejected:rate_limited"
else
  sleep 61
  check "budgets: rate window recovers but lifetime allowance is not reset by fallback" "200 200 credential_max_requests" \
    "$(budget_request "$budget_ph") $(budget_request "$budget_ph") $(budget_request "$budget_ph")"
  mv .state/vault/mock-openai-key .state/vault/mock-openai-key.budget-away
  check "budgets: exhausted requests are refused before a missing source is read" "credential_max_requests" "$(budget_request "$budget_ph")"
  mv .state/vault/mock-openai-key.budget-away .state/vault/mock-openai-key
  budget_denials="rejected:max_requests rejected:rate_limited"
fi
kill -CONT "$serve_pid"
trap - EXIT
check "budgets: denials appear in the grant's audit timeline" "$budget_denials" \
  "$($vp audit --grant "$budget_id" | awk -F'\t' '$4 ~ /^rejected:(rate_limited|max_requests)$/ {print $4}' | sort -u | paste -sd' ')"
race_ph=$($vp grant mock-openai-key --machine local --var BUDGET_RACE --host httpbin.org --path '/anything/budget/*' --max-requests 7 2>/dev/null | cut -d= -f2)
budget_pids=()
for i in $(seq 12); do budget_request "$race_ph" >".state/budget-race-$i" & budget_pids+=($!); done
wait "${budget_pids[@]}"
sleep 1
check "budgets: concurrent requests admit exactly the independent grant's seven slots, including upstream failures" "7 5 7" \
  "$(cat .state/budget-race-* | grep -cxE '200|HTTP 502') $(cat .state/budget-race-* | grep -cx credential_max_requests) $($vp audit --grant "$race_ph" | awk -F'\t' '$4 == "swapped" {n++} END {print n+0}')"
rm -f .state/budget-race-*
flight_ph=$($vp grant mock-openai-key --machine local --var BUDGET_FLIGHT --host httpbin.org --path '/anything/budget-flight/*' --max-requests 2 2>/dev/null | cut -d= -f2)
curl -s --cacert .state/ca/ca.crt -x "http://vp:$(cat .state/machine-token)@127.0.0.1:8080" \
  -H "Authorization: Bearer $flight_ph" -D .state/budget-flight.headers -o /dev/null -w '%{http_code}' \
  https://httpbin.org/anything/budget-flight/base64-start-then-line-breaks >.state/budget-flight.status &
flight_pid=$!
wait_until 5 grep -qi '^Content-Type: text/plain' .state/budget-flight.headers
$vp apply >/dev/null
check "budgets: an old in-flight pipeline shares its remaining counter with the new one" "200 credential_max_requests" \
  "$(budget_request "$flight_ph" /anything/budget-flight/x) $(budget_request "$flight_ph" /anything/budget-flight/x)"
$vp revoke "$flight_ph" >/dev/null
wait "$flight_pid"
check "budgets: retirement does not invalidate an old pipeline's admitted stream" "200" "$(cat .state/budget-flight.status)"
rm -f .state/budget-flight.headers .state/budget-flight.status
pair_request() {
  local args=(-X POST) out
  [[ $1 == - ]] || args+=(-H "Authorization: Bearer $1")
  [[ $2 == - ]] || args+=(-H "X-Api-Key: $2")
  out=$(curl -s --cacert .state/ca/ca.crt -x "http://vp:$(cat .state/machine-token)@127.0.0.1:8080" "${args[@]}" -w '\n%{http_code}' "https://httpbin.org${3:-/anything/budget-pair/x}")
  if [[ ${out##*$'\n'} == 200 ]]; then echo 200; else jq -er '.error' <<<"${out%$'\n'*}" 2>/dev/null || echo "HTTP ${out##*$'\n'}"; fi
}
spent() {
  curl -s -H "Authorization: Bearer $(cat .state/mgmt-token)" http://127.0.0.1:9092/v1/budgets | jq -r --arg id "$(rules_id "$1")" '.[$id].requests'
}
pair_a=$($vp grant mock-openai-key --machine local --var BUDGET_PAIR_A --host httpbin.org --path '/anything/budget-pair/*' --max-requests 3 2>/dev/null | cut -d= -f2)
pair_b=$($vp grant mock-openai-key --machine local --var BUDGET_PAIR_B --header X-Api-Key --host httpbin.org --path '/anything/budget-pair/*' --max-requests 1 2>/dev/null | cut -d= -f2)
pair_c=$($vp grant mock-openai-key --machine local --var BUDGET_PAIR_C --header X-Api-Key --host httpbin.org --path '/anything/budget-pair-c/*' --max-requests 3 2>/dev/null | cut -d= -f2)
check "budgets: two grants on different headers spend their own slots" "200 1" "$(pair_request - "$pair_b") $(spent "$pair_b")"
check "budgets: a request refused by another grant's exhausted budget spends no slot" "credential_max_requests 0" \
  "$(pair_request "$pair_a" "$pair_b") $(spent "$pair_a")"
check "budgets: a request refused as outside another grant's rules spends no slot" "credential_outside_rules 0 0" \
  "$(pair_request "$pair_a" "$pair_c") $(spent "$pair_a") $(spent "$pair_c")"
check "budgets: slots a refused request did not spend remain available" "200 200 200 credential_max_requests" \
  "$(pair_request "$pair_a" -) $(pair_request "$pair_a" -) $(pair_request "$pair_a" -) $(pair_request "$pair_a" -)"
revoke_smoke_local
other_tok=$($vp machine add smoke-removed 127.0.0.2 | enroll_other)
check "machine rm: reusing a name never revives its old placeholder" "403 credential_revoked" "$(from_other "$ph_removed")"
check "machine rm: the owner list and audit record the revocation" "revoked 1" \
  "$($vp list --json | jq -r --arg id "$id_removed" '.grants[] | select(.grant_id == $id) | .status') $($vp audit --grant "$id_removed" | awk -F'\t' '$4 == "revoked" {n++} END {print n+0}')"
$vp machine rm smoke-removed >/dev/null
