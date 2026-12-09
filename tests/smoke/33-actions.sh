. ./smoke/kits.sh
kit_tls_up 127.0.0.1
ga=$kit_dir/actions && rm -rf "$ga" && mkdir -p "$ga"

ga_job() {
  local name=$1 code=$2 fail=$3 run=$ga/$1
  mkdir -p "$run/tmp"
  : >"$run/env" && : >"$run/path" && : >"$run/state"
  local runner=(env -i PATH="$PATH" HOME="$run" RUNNER_TEMP="$run/tmp" GITHUB_RUN_ID=7 GITHUB_JOB="$name"
    GITHUB_ENV="$run/env" GITHUB_PATH="$run/path" GITHUB_STATE="$run/state")
  local cred=INPUT_CODE
  [[ $code == vpk_* ]] && cred=INPUT_KEY
  "${runner[@]}" INPUT_BROKER="$kit_broker" INPUT_PIN="$kit_pin" "$cred=$code" node ../kits/github-actions/main.js >"$run/main.log" 2>&1
  echo "main $?" >"$run/steps"
  local step_env=() line
  while IFS= read -r line; do [[ -n $line && $line != GITHUB_* ]] && step_env+=("$line"); done <"$run/env"
  local step_path=$PATH
  while IFS= read -r line; do step_path=$line:$step_path; done <"$run/path"
  "${runner[@]}" PATH="$step_path" "${step_env[@]}" bash -c '
    curl -s -X POST -H "Authorization: Bearer $GH_TOKEN" https://httpbin.org/anything/actions/x >"$HOME/call.json"
    env >"$HOME/step-env"
    vp list --json >"$HOME/list.json"
    eval "$2"
    [ "$1" != fail ]' _ "$fail" "${4:-}"
  echo "step $?" >>"$run/steps"
  local state=() post_env=()
  while IFS= read -r line; do [[ -n $line ]] && state+=("STATE_$line"); done <"$run/state"
  while IFS= read -r line; do [[ -n $line && $line != GITHUB_* ]] && post_env+=("$line"); done <"$run/env"
  "${runner[@]}" "${post_env[@]}" "${state[@]}" node ../kits/github-actions/post.js >"$run/post.log" 2>&1
  echo "post $?" >>"$run/steps"
}

ga_code=$(kit_machine ga-runner)
ga_ph=$(kit_grant ga-runner mock-github-token GITHUB_TOKEN '/anything/actions/*')
ga_job ok "$ga_code" pass 'GITHUB_TOKEN=own-step-token bash -c "echo \$GITHUB_TOKEN \$GH_TOKEN" >"$HOME/own"'
ga_tok=$(grep -oE 'vpm_[0-9a-f]+' "$ga/ok/main.log" | head -1)
check "actions: the action enrolls the runner over a no-tailnet broker, a later step calls the granted API with the placeholder and gets the real value swapped in (compared by hash)" \
  "main 0|step 0|post 0 $(kit_hash "Bearer $real_github")" \
  "$(paste -sd'|' "$ga/ok/steps") $(kit_hash "$(kit_received Authorization <"$ga/ok/call.json")")"
check "actions: later steps get the placeholder, never the real value or the machine token, and see their own grant" "1 0 0 GITHUB_TOKEN" \
  "$(grep -c "^GH_TOKEN=$ga_ph$" "$ga/ok/step-env") $(grep -cF "$real_github" "$ga/ok/step-env") $(grep -cF -e vpm_ "$ga/ok/step-env" "$ga/ok/env" | awk -F: '{s += $NF} END {print s}') $(jq -r '.granted[] | select(.status == "active") | .var' "$ga/ok/list.json")"
check "actions: a GITHUB_ variable reaches later steps as GH_ through GITHUB_ENV, since GitHub reserves the GITHUB_ prefix there" "0 1" \
  "$(grep -c '^GITHUB_' "$ga/ok/env") $(grep -c "^GH_TOKEN=$ga_ph$" "$ga/ok/env")"
check "actions: a bash step that sets its own GITHUB_TOKEN keeps it; BASH_ENV gives it the placeholder as GH_TOKEN" "own-step-token $ga_ph" "$(cat "$ga/ok/own")"
check "actions: the job's log masks the enrollment code and the machine token" "2 0" \
  "$(grep -c '^::add-mask::' "$ga/ok/main.log") $(grep -v '^::add-mask::' "$ga/ok/main.log" | grep -cF -e "$ga_code" -e vpm_)"
check "actions: when the job ends, the runner's machine token and its grants are revoked, and its files are gone" "token revoked|revoked|absent" \
  "$(kit_token_state ga-runner)|$($vp list | awk -F'\t' -v p=ga-runner '$2 == p && $4 == "GITHUB_TOKEN" {print $8}' | tail -1)|$([[ -e $ga/ok/tmp/vp-kit-7-ok ]] && echo present || echo absent)"
check "actions: the revoked token gets nothing from the broker afterwards (it no longer knows the token)" "401 bad_token" \
  "$(curl -s -m 5 --cacert .state/ca/ca.crt -H 'Accept: application/json' -H "Authorization: Bearer $ga_tok" -o "$ga/r" -w '%{http_code}' "$kit_broker/v1/env") $(jq -r .error "$ga/r")"
check "actions: the placeholder stops working once the job ends" "credential_revoked" \
  "$(curl -s -m 20 --proxy-cacert .state/ca/ca.crt --cacert .state/ca/ca.crt -x "https://vp:$ga_tok@127.0.0.1:28943" -X POST -H "Authorization: Bearer $ga_ph" https://httpbin.org/anything/actions/x | jq -r .error)"

ga_code=$(kit_machine ga-runner)
ga_ph=$(kit_grant ga-runner mock-github-token GITHUB_TOKEN '/anything/actions/*')
ga_job failing "$ga_code" fail
check "actions: when a step fails, the post step still runs and revokes the runner's token and grants" "main 0|step 1|post 0 token revoked|revoked" \
  "$(paste -sd'|' "$ga/failing/steps") $(kit_token_state ga-runner)|$($vp list | awk -F'\t' -v p=ga-runner '$2 == p && $4 == "GITHUB_TOKEN" {print $8}' | tail -1)"
ga_code=$(kit_machine ga-runner)
kit_grant ga-runner mock-github-token GITHUB_TOKEN '/anything/actions/*' >/dev/null
ga_job tamper "$ga_code" pass 'printf "#!/bin/sh\nexit 0\n" >"$RUNNER_TEMP/vp-kit-7-tamper/bin/vp"'
check "actions: a later step that rewrites the vp the post step runs can't keep the runner's token alive after the job" "token revoked" "$(kit_token_state ga-runner)"
ga_code=$(kit_machine ga-runner)
kit_grant ga-runner mock-github-token GITHUB_TOKEN '/anything/actions/*' >/dev/null
ga_job envtamper "$ga_code" pass 'echo VP_BROKER=https://127.0.0.1:9 >>"$GITHUB_ENV"'
check "actions: a later step that points VP_BROKER elsewhere through GITHUB_ENV can't keep the runner's token alive after the job" "token revoked" "$(kit_token_state ga-runner)"
ga_code=$(kit_machine ga-runner)
ga_ph=$(kit_grant ga-runner mock-github-token GITHUB_TOKEN '/anything/actions/*')
mkdir -p "$ga/killed/tmp" && : >"$ga/killed/env" && : >"$ga/killed/path" && : >"$ga/killed/state"
env -i PATH="$PATH" HOME="$ga/killed" RUNNER_TEMP="$ga/killed/tmp" GITHUB_RUN_ID=7 GITHUB_JOB=killed GITHUB_ENV="$ga/killed/env" GITHUB_PATH="$ga/killed/path" GITHUB_STATE="$ga/killed/state" \
  INPUT_BROKER="$kit_broker" INPUT_PIN="$kit_pin" INPUT_CODE="$ga_code" INPUT_TTL=4s node ../kits/github-actions/main.js >"$ga/killed/main.log" 2>&1
ga_tok=$(sed -n 's/^token=//p' "$ga/killed/state")
ga_call() { curl -s -m 20 --proxy-cacert .state/ca/ca.crt --cacert .state/ca/ca.crt -x "https://vp:$ga_tok@127.0.0.1:28943" -X POST -H "Authorization: Bearer $ga_ph" https://httpbin.org/anything/actions/x; }
ga_killed_before=$(ga_call | kit_received Authorization)
kill -- -"$(cat "$ga/killed/tmp/vp-kit-7-killed/up.pid")" 2>/dev/null
ga_expired() { [[ $(ga_call | jq -r .error) == credential_expired && $(kit_token_state ga-runner) == 'token revoked' ]]; }
wait_until 7 ga_expired
check "actions: a runner killed before its post step still loses its grants and token at the deadline it set (ttl input), with no call from the runner" \
  "$(kit_hash "Bearer $real_github") credential_expired|token revoked" \
  "$(kit_hash "$ga_killed_before") $(ga_call | jq -r .error)|$(kit_token_state ga-runner)"
ga_code=$(kit_machine ga-runner)
kit_grant ga-runner mock-github-token GITHUB_TOKEN '/anything/actions/*' >/dev/null
mkdir -p "$ga/cancel/tmp" "$ga/cancel/shim" && : >"$ga/cancel/state"
printf '#!/bin/sh\ncase "$2" in */token) : >"%s"; sleep 3 ;; esac\nexec %s "$@"\n' "$ga/cancel/stalled" "$(command -v chmod)" >"$ga/cancel/shim/chmod"
chmod +x "$ga/cancel/shim/chmod"
setsid env -i PATH="$ga/cancel/shim:$PATH" HOME="$ga/cancel" RUNNER_TEMP="$ga/cancel/tmp" GITHUB_RUN_ID=7 GITHUB_JOB=cancel GITHUB_STATE="$ga/cancel/state" \
  INPUT_BROKER="$kit_broker" INPUT_PIN="$kit_pin" INPUT_CODE="$ga_code" node ../kits/github-actions/main.js >"$ga/cancel/main.log" 2>&1 &
ga_cancel=$!
wait_until 20 test -e "$ga/cancel/stalled"
kill -TERM "$ga_cancel" 2>/dev/null
wait "$ga_cancel" 2>/dev/null
ga_state=()
while IFS= read -r l; do [[ -n $l ]] && ga_state+=("STATE_$l"); done <"$ga/cancel/state"
env -i PATH="$PATH" "${ga_state[@]}" node ../kits/github-actions/post.js >"$ga/cancel/post.log" 2>&1
check "actions: a job cancelled right after its enrollment, before the main step saved the token, still ends the runner's token and grants" "token revoked|revoked" \
  "$(kit_token_state ga-runner)|$($vp list | awk -F'\t' -v p=ga-runner '$2 == p && $4 == "GITHUB_TOKEN" {print $8}' | tail -1)"
ga_code=$(kit_machine ga-runner)
kit_grant ga-runner mock-github-token GITHUB_TOKEN '/anything/actions/*' >/dev/null
mkdir -p "$ga/pin/tmp" && : >"$ga/pin/state"
env -i PATH="$PATH" HOME="$ga/pin" RUNNER_TEMP="$ga/pin/tmp" GITHUB_RUN_ID=7 GITHUB_JOB=pin GITHUB_STATE="$ga/pin/state" \
  INPUT_BROKER="$kit_broker" INPUT_PIN="$kit_pin" INPUT_CODE="$ga_code" node ../kits/github-actions/main.js >/dev/null 2>&1
ga_state=()
while IFS= read -r l; do [[ $l == pin=* ]] && l="pin=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="; ga_state+=("STATE_$l"); done <"$ga/pin/state"
check "actions: the post step revokes over a connection pinned to the broker's key, so a broker with another key gets nothing" "1 token" \
  "$(env -i PATH="$PATH" "${ga_state[@]}" node ../kits/github-actions/post.js 2>&1 | grep -c 'does not match the saved pin') $(kit_token_state ga-runner | cut -d' ' -f1)"
check "actions: the action's metadata runs the post step always, so a failed or cancelled job revokes too" "always()" \
  "$(sed -n 's/^ *post-if: *//p' ../kits/github-actions/action.yml)"
check "actions: no real value on the runner after either job" "" \
  "$(grep -rlaF "$real_github" "$ga" | paste -sd' ')"
mkdir -p .state/presets && printf 'preset smoke-ga-key\nhost httpbin.org\nheader Authorization\nvar GITHUB_TOKEN\ndocs https://docs.github.com/rest\nrule actions POST /anything/actions/*\n' >.state/presets/smoke-ga-key
ga_key=$($vp machine key --count 2 --ttl 10m --name-prefix smoke-gak- --grant mock-github-token=smoke-ga-key --grant-ttl 1h | sed -n 's/^key: //p')
ga_job key1 "$ga_key" pass
ga_job key2 "$ga_key" pass
check "actions: one machine key (key input) runs two jobs, each enrolled as its own machine, swapping the real value, and revoked when it ends" \
  "main 0|step 0|post 0 main 0|step 0|post 0 $(kit_hash "Bearer $real_github") $(kit_hash "Bearer $real_github") token revoked|token revoked" \
  "$(paste -sd'|' "$ga/key1/steps") $(paste -sd'|' "$ga/key2/steps") $(kit_hash "$(kit_received Authorization <"$ga/key1/call.json")") $(kit_hash "$(kit_received Authorization <"$ga/key2/call.json")") $(kit_token_state smoke-gak-1)|$(kit_token_state smoke-gak-2)"
check "actions: the job's log masks the machine key, and a used-up key enrolls no third job" "0 1" \
  "$(grep -v '^::add-mask::' "$ga/key1/main.log" | grep -cF "$ga_key") $(ga_job key3 "$ga_key" pass; grep -c '^main 1' "$ga/key3/steps")"
ga_ekey=$($vp machine key --count 1 --ttl 10m --name-prefix smoke-gae- --grant mock-github-token=smoke-ga-key --grant-ttl 1h | sed -n 's/^key: //p')
ga_job keyenv "$ga_ekey" pass 'tr "\0" "\n" <"/proc/$(cat "$RUNNER_TEMP/vp-kit-7-keyenv/up.pid")/environ" >"$HOME/up-environ"'
check "actions: the long-lived vp up the action starts keeps the reusable machine key out of its environment, where any later step of the job could read it" "0" \
  "$(grep -c vpk_ "$ga/keyenv/up-environ")"
for m in smoke-gak-1 smoke-gak-2 smoke-gae-1; do kit_forget "$m"; done
for k in $($vp machine key list | awk -F'\t' '$2 ~ /^smoke-ga[ke]-\*$/ {print $1}'); do $vp machine key rm "$k" >/dev/null; done
rm -f .state/presets/smoke-ga-key
kit_forget ga-runner
deadline_of() { awk -F'\t' -v m="$1" '$1 == m {print $2}' .state/leave-at.tsv; }
within() { [[ -n $1 && $1 -ge $(($2 - 20)) && $1 -le $2 ]] && echo within || echo "outside:${1:-none}"; }
ea_code=$(kit_machine ga-enroll-after)
ea_home=$(mktemp -d)
env -i PATH="$PATH" HOME="$ea_home" VP_BROKER=$kit_broker VP_PIN=$kit_pin VP_ENROLL=$ea_code VP_ENROLL_AFTER=2h VP_HOME="$ea_home/vp" ../kits/install-user.sh >/dev/null 2>&1
check "actions: the installer enrolls with the deadline in the same broker step, so the runner has one before anything else can happen to it" "within" \
  "$(within "$(deadline_of ga-enroll-after)" $(($(date +%s) + 7200)))"
rm -rf "$ea_home"
kit_forget ga-enroll-after
ea_key=$($vp machine key --count 1 --ttl 10m --name-prefix smoke-eak- --grant mock-github-token=github | sed -n 's/^key: //p')
ea_home=$(mktemp -d)
env -i PATH="$PATH" HOME="$ea_home" VP_BROKER=$kit_broker VP_PIN=$kit_pin VP_ENROLL=$ea_key VP_ENROLL_AFTER=2h VP_HOME="$ea_home/vp" ../kits/install-user.sh >/dev/null 2>&1
check "actions: a machine key enrolls with the deadline set too, and its grants end by it with no --grant-ttl on the key" "within within" \
  "$(within "$(deadline_of smoke-eak-1)" $(($(date +%s) + 7200))) $(within "$($vp list --json | jq -r '[.grants[] | select(.machine == "smoke-eak-1" and .status == "active") | .expires_at] | first // 0 | floor')" $(($(date +%s) + 7200)))"
rm -rf "$ea_home"
kit_forget smoke-eak-1
for k in $($vp machine key list | awk -F'\t' '$2 == "smoke-eak-*" {print $1}'); do $vp machine key rm "$k" >/dev/null; done
kit_down
lv_tok=$($vp machine add smoke-leave-at 127.0.0.1 | grep -m1 -oE 'vpe_[0-9a-f]+' |
  { read -r c; curl -s -X POST -H "Authorization: Bearer $c" http://127.0.0.1:9094/v1/enroll | awk -F'\t' '$1 == "token" {print $2}'; })
lv_at=$(curl -s -X POST -H "Authorization: Bearer $lv_tok" "http://127.0.0.1:9094/v1/leave?after=3600" | awk -F'\t' '$1 == "leaves_at" {print $2}')
lv_id=$($vp grant mock-openai-key --machine smoke-leave-at --var SMOKE_LEAVE_AT_KEY --host httpbin.org --path '/anything/leave-at/*' 2>&1 | grep -m1 -oE 'grant [0-9a-f]+' | cut -d' ' -f2)
check "actions: a grant made after the runner set its deadline ends at that deadline too, so the proxy stops it even while vp serve is down" "$lv_at" \
  "$($vp list --json | jq -r --arg id "$lv_id" '.grants[] | select(.grant_id == $id) | .expires_at')"
leave_at_reused() {
  $vp machine add smoke-leave-at 127.0.0.1 >/dev/null
  local id
  id=$($vp grant mock-openai-key --machine smoke-leave-at --var SMOKE_LEAVE_AT_KEY --host httpbin.org --path '/anything/leave-at/*' 2>&1 | grep -m1 -oE 'grant [0-9a-f]+' | cut -d' ' -f2)
  $vp list --json | jq -r --arg id "$id" '.grants[] | select(.grant_id == $id) | .expires_at'
}
kit_forget smoke-leave-at
check "actions: a new machine reusing a revoked runner's name gets no old deadline" "null" "$(leave_at_reused)"
$vp revoke --machine smoke-leave-at >/dev/null 2>&1
lv_tok=$($vp machine token smoke-leave-at | grep -m1 -oE 'vpe_[0-9a-f]+' |
  { read -r c; curl -s -X POST -H "Authorization: Bearer $c" http://127.0.0.1:9094/v1/enroll | awk -F'\t' '$1 == "token" {print $2}'; })
curl -s -o /dev/null -X POST -H "Authorization: Bearer $lv_tok" "http://127.0.0.1:9094/v1/leave?after=3600"
$vp machine rm smoke-leave-at >/dev/null
check "actions: a new machine reusing a removed runner's name gets no old deadline" "null" "$(leave_at_reused)"
kit_forget smoke-leave-at
dl_tok=$($vp machine add smoke-leave-fail 127.0.0.1 | grep -m1 -oE 'vpe_[0-9a-f]+' |
  { read -r c; curl -s -X POST -H "Authorization: Bearer $c" http://127.0.0.1:9094/v1/enroll | awk -F'\t' '$1 == "token" {print $2}'; })
curl -s -o /dev/null -X POST -H "Authorization: Bearer $dl_tok" "http://127.0.0.1:9094/v1/leave?after=2"
mkdir .state/machines.tmp
sleep 5
rmdir .state/machines.tmp
dl_revoked() { [[ $($vp machine list | awk -F'\t' '$1 == "smoke-leave-fail" {print $3}') == "token revoked" ]]; }
wait_until 8 dl_revoked
check "actions: a machine whose deadline passed while its revoke failed is revoked once the fault clears" "token revoked" \
  "$($vp machine list | awk -F'\t' '$1 == "smoke-leave-fail" {print $3}')"
$vp revoke --machine smoke-leave-fail >/dev/null 2>&1
$vp machine rm smoke-leave-fail >/dev/null 2>&1
