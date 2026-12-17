check "vp list: on the broker, the owner's view, and it says so" "1 owner" \
  "$(script -qec "$vp list" /dev/null | grep -c "owner's view on the broker") $($vp list --json | jq -r .view)"
check "vp list: anywhere else, this machine's own view from the broker" "This machine's view: machine local" \
  "$(away list | head -1 | grep -o "This machine's view: machine local")"
closed_stdout() { python3 -c 'import os, subprocess, sys; r, w = os.pipe(); os.close(r); p = subprocess.run(sys.argv[1:], stdout=w, stderr=subprocess.PIPE); print(p.returncode, p.stderr.count(b"panicked"))' "$@"; }
check "vp list: into a pipe that is already closed, as with | head, it stops quietly, on the broker and on a machine" "141 0|141 0" \
  "$(closed_stdout "$vp" list)|$(closed_stdout ../target/release/vp-machine list)"
check "vp list --mine: the machine's view on the broker too" "machine local" "$($vp list --mine --json | jq -r '"\(.view) \(.machine)"')"
mine=$(away list --json)
check "vp list --json: a grant's variable, secret, host, rules in plain words, status and expiry" \
  "GITHUB_TOKEN mock-github-token httpbin.org GET on /anything/github and below active never" \
  "$(jq -r --arg id "$(rules_id ph_fixture_github_2b81d4c7a90e3f16)" '.granted[] | select(.grant_id == $id) | "\(.var) \(.secret) \(.host) \(.allowed) \(.status) \(.expires)"' <<<"$mine")"
ph=$($vp grant mock-anthropic-key --machine local --provider anthropic --ttl 1h 2>/dev/null | cut -d= -f2)
id=$(rules_id "$ph")
check "vp list --json: a preset grant names its provider, rules and expiry time" \
  "anthropic api.anthropic.com GET or POST on /v1/messages and below or /v1/models and below or /v1/complete; or GET on /api/claude_code/settings or /api/claude_code/policy_limits 59" \
  "$(away list --json | jq -r --arg id "$id" '.granted[] | select(.grant_id == $id) | "\(.provider) \(.host) \(.allowed) \((.expires_at - now) / 60 | floor)"')"
ended_before=$(away list | sed -n '/^Ended/,/^$/p' | grep -c ANTHROPIC_API_KEY)
check "vp list: readable, with the provider" "1" "$(away list | sed '/^Ended/,$d' | grep -c "ANTHROPIC_API_KEY  *mock-anthropic-key  *anthropic: api.anthropic.com  *[^ ].*  GET or POST on /v1/messages and below")"
$vp revoke "$ph" >/dev/null
check "vp list: a revoked grant shows as ended, and its secret as one to ask for" "revoked|$((ended_before + 1))|secret $VP_UI_URL/grant?machine=local&secret=mock-anthropic-key" \
  "$(away list --json | jq -r --arg id "$id" '.granted[] | select(.grant_id == $id) | .status')|$(away list | sed -n '/^Ended/,/^$/p' | grep -c ANTHROPIC_API_KEY)|$(away list --json | jq -r '.available[] | select(.name == "mock-anthropic-key") | "\(.kind) \(.grant_link)"')"
fake_vault_check "vp list: 1Password fields not added to vp are hidden, in text and JSON" "0 secret" \
  "$({ away list; echo "$mine"; } | grep -c -e 'str1/live' -e 'Stripe ✨') $(jq -r '[.available[].kind] | unique | join(",")' <<<"$mine")"
check "vp list: no values or placeholders in either view" "0" \
  "$({ away list; away list --json; $vp list --json; } | grep -cF -e "$real_openai" -e "$real_github" -e "$real_webhook" -e sk-MOCK -e MOCK-op -e MOCK-bws -e ph_)"

lst() {
  local out; out=$(curl -s --interface "$1" -H 'Accept: application/json' ${2:+-H "Authorization: Bearer $2"} -w '\n%{http_code}' 'http://127.0.0.1:9094/v1/list?format=json')
  echo "${out##*$'\n'} $(jq -r 'if .error then "\(.error) \(.message | test("owner"))" else .machine end' <<<"${out%$'\n'*}")"
}
check "refusal not_registered" "403 not_registered true" "$(lst 127.0.0.2)"
check "refusal not_registered: plain text for curl without Accept" "127.0.0.2 is not a registered machine." \
  "$(curl -s --interface 127.0.0.2 http://127.0.0.1:9094/v1/list | cut -d' ' -f1-6)"
list_tok=$($vp machine add smoke-list 127.0.0.2 | enroll_other)
$vp grant mock-stripe-key --machine smoke-list --var SMOKE_LIST_KEY --host httpbin.org >/dev/null 2>&1
check "vp list: each machine sees only its own grants" "200 smoke-list|SMOKE_LIST_KEY|0" \
  "$(lst 127.0.0.2 "$list_tok")|$(curl -s --interface 127.0.0.2 -H "Authorization: Bearer $list_tok" 'http://127.0.0.1:9094/v1/list?format=json' | jq -r '[.granted[].var] | join(",")')|$(away list --json | grep -c SMOKE_LIST_KEY)"
check "refusal no_token" "401 no_token true" "$(lst 127.0.0.2 '')"
check "refusal bad_token" "401 bad_token true" "$(lst 127.0.0.2 vpm_0000)"
check "refusal credential_wrong_machine: this machine's token from another address" "403 credential_wrong_machine true" \
  "$(lst 127.0.0.2 "$(cat "$VP_TOKEN_FILE")")"
$vp revoke --machine smoke-list >/dev/null
check "refusal token_revoked" "403 token_revoked true" "$(lst 127.0.0.2 "$list_tok")"
$vp machine rm smoke-list >/dev/null
check "refusal broker_unreachable from vp list --json" "broker_unreachable true" \
  "$(VP_BROKER=http://127.0.0.1:1 away list --json 2>&1 >/dev/null | jq -r '"\(.error) \(.message | test("owner"))"')"
check "refusal broker_unreachable: plain text without --json" "vp: broker unreachable at http://127.0.0.1:1" \
  "$(VP_BROKER=http://127.0.0.1:1 away list 2>&1 | grep -o '^vp: broker unreachable at http://127.0.0.1:1')"
check "refusal no_token from vp, without a token file" "no_token true" \
  "$(VP_TOKEN_FILE=/nonexistent away list --json 2>&1 >/dev/null | jq -r '"\(.error) \(.message | test("owner"))"')"
check "refusal not_granted from vp run, with the variable and the grant link" "not_granted local NOPE_TOKEN $VP_UI_URL/grant?machine=local" \
  "$(echo 'NOPE_TOKEN proxy' | VP_JSON=1 $vp run --schema /dev/stdin -- true 2>&1 | jq -r '"\(.error) \(.machine) \(.var) \(.grant_link)"')"
check "refusal proxy_unreachable from vp run" "proxy_unreachable" "$(VP_JSON=1 VP_PROXY=http://127.0.0.1:1 $vp run -- true 2>&1 | jq -r .error)"
check "refusal from the proxy: the same shape (error, id, message) and the X-Iron-Denied header" "error,id,message outside_rules" \
  "$($vp run -- curl -s -D /tmp/smoke-denied.h -X POST -H 'Authorization: Bearer ph_fixture_github_2b81d4c7a90e3f16' https://httpbin.org/anything/github/x | jq -r 'keys | join(",")') $(tr -d '\r' </tmp/smoke-denied.h | awk -F': ' 'tolower($1) == "x-iron-denied" {print $2}')"
check "AGENTS.md snippet: the machine installer documents every refusal code" "13" \
  "$(for c in not_granted credential_outside_rules credential_revoked credential_expired credential_wrong_machine credential_no_client_credential \
       no_token bad_token token_revoked not_registered broker_unreachable proxy_unreachable relay_refused; do grep -q "\`$c\`" ../install/machine.sh && echo; done | wc -l)"
reuse=smoke-list-reuse-$RANDOM
reuse_tok=$($vp machine add $reuse 127.0.0.2 | enroll_other)
$vp grant mock-stripe-key --machine $reuse --var SMOKE_REUSE_OLD --host old.example.com >/dev/null 2>&1
$vp grant mock-github-token --machine $reuse --var SMOKE_REUSE_ENDED --host ended.example.com --ttl 1s >/dev/null 2>&1
sleep 2
$vp machine rm $reuse >/dev/null
reuse_tok=$($vp machine add $reuse 127.0.0.2 | enroll_other)
$vp grant mock-openai-key --machine $reuse --var SMOKE_REUSE_NEW --host httpbin.org >/dev/null 2>&1
reuse_list=$(curl -s --interface 127.0.0.2 -H "Authorization: Bearer $reuse_tok" 'http://127.0.0.1:9094/v1/list?format=json')
check "vp list: a machine re-added under a removed machine's name sees none of the old machine's grants, active or ended" "SMOKE_REUSE_NEW|0" \
  "$(jq -r '[.granted[].var] | join(",")' <<<"$reuse_list")|$(grep -c -e old.example.com -e ended.example.com -e SMOKE_REUSE_OLD -e SMOKE_REUSE_ENDED <<<"$reuse_list")"
check "vp machine rm: the machine's active grants are revoked, so a new machine under its name can't use them; the owner keeps the history" "SMOKE_REUSE_NEW|revoked expired never" \
  "$(curl -s --interface 127.0.0.2 -H "Authorization: Bearer $reuse_tok" 'http://127.0.0.1:9094/v1/env' | awk -F'\t' 'NR > 1 {print $1}' | paste -sd,)|$($vp list | awk -F'\t' '$2 == "'"$reuse"'" {print $NF}' | paste -sd' ')"
$vp revoke --machine $reuse >/dev/null
$vp machine rm $reuse >/dev/null
