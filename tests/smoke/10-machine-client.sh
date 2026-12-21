mc=../target/release/vp-machine
aw() { (cd / && VP_CA="$here/.state/ca/ca.crt" "$here/$mc" "$@"); }
check "machine client: every owner command is refused, as not a command here" "0 18" "$(ok=0 said=0
  for c in 'secret list' 'secret add x file:/etc/hostname' 'grant mock-openai-key --machine local --provider openai' providers \
    'revoke x' 'machine list' 'machine add x 10.9.9.9' 'op list' 'connect list' 'allow list' audit 'env local' prune apply \
    'serve --interval 1' 'backup run' 'restore - --key x' 'log /tmp/smoke-machine-log'; do
    out=$(aw $c 2>&1 </dev/null) && ok=$((ok+1)); [[ $out == *"not a command on this machine"* ]] && said=$((said+1)); done
  echo "$ok $said")"
check "machine client: nothing changed on the broker by them" "0 0" "$($vp machine list | grep -c '^x	') $($vp secret list | grep -c '^x	')"
check "machine client: its help names no owner command or provider" "0 1" \
  "$(aw --help | grep -ciE 'vp (grant|secret|revoke|machine|providers|connect|allow|serve|backup|audit|apply|prune)|provider|aws|openai') $(aw --help | grep -c 'vp run')"
widest() { awk '{ if (length > w) w = length } END { print w }'; }
help_in_terminal() { script -qec "stty cols $1; COLUMNS= ${*:2}" /dev/null | tr -d '\r' | widest; }
check "help: both binaries wrap piped help at 80 columns, and a terminal's help at its full width" "80 80 100 100 1 1" \
  "$(for cols in pipe 100 300; do for help in "$here/$vp grant --help" "$here/$mc --help"; do
       if [[ $cols == pipe ]]; then COLUMNS= $help | widest; elif [[ $cols == 100 ]]; then help_in_terminal $cols $help; else (( $(help_in_terminal $cols $help) > 140 )) && echo 1 || echo 0; fi; done; done | paste -sd' ')"
check "help: vp --help lists commands only, and each command's help only its own forms" "0 1 6 6 6 6" \
  "$($vp --help | grep -c '\[') $($vp --help | grep -c '^  vp connect  ') $($vp connect --help | grep -c '^  vp ') $($vp connect --help | grep -c '^  vp connect ') $($vp connect oauth2 -h | grep -c '^  vp connect ') $($vp help connect | grep -c '^  vp connect ')"
check "broker: vp setup takes every harness the machine client does" "1" "$($vp setup 2>&1 | grep -c 'nanocode|claude|codex|cursor')"
check "help: reflowed, every description is still there" "1 1" \
  "$(COLUMNS=300 $vp grant --help | grep -c 'give the machine a placeholder.*replaces an earlier grant of it$') $(aw --help | grep -c '^  vp pair  ')"
check "machine client: no preset or store data compiled in" "0" \
  "$(grep -c -a -F -e api.openai.com -e api.anthropic.com -e api.stripe.com -e api.github.com -e AKIAVP -e /v1/chat/completions -e grants.tsv -e secrets.tsv -e 'vp grant' $mc)"
check "machine client: the broker's vp still has the presets" "1" "$($vp providers | grep -c '^anthropic')"
check "machine client: vp run gives this machine's placeholder" "ph_fixture_openai_7f3a9c4e8b21d605" "$(aw run -- printenv OPENAI_API_KEY)"
check "machine client: vp run's request is swapped upstream" "Bearer $real_openai" \
  "$(aw run -- curl -sS -X POST -H 'Authorization: Bearer ph_fixture_openai_7f3a9c4e8b21d605' https://httpbin.org/anything/openai/v1/chat | jq -r '(.received.Authorization | values | @base64d | @base64d)')"
check "machine client: vp list is the broker's machine view" "$(away list --json | jq -c '.granted | map(.grant_id)')" "$(aw list --json | jq -c '.granted | map(.grant_id)')"
ph=$($vp grant mock-anthropic-key --machine local --provider anthropic --ttl 1h 2>/dev/null | cut -d= -f2)
check "machine client: a preset grant's provider and plain rules, from the broker" \
  "anthropic GET or POST on /v1/messages and below or /v1/models and below or /v1/complete; or GET on /api/claude_code/settings or /api/claude_code/policy_limits|1" \
  "$(aw list --json | jq -r --arg id "$(rules_id "$ph")" '.granted[] | select(.grant_id == $id) | "\(.provider) \(.allowed)"')|$(aw list | sed '/^Ended/q' | grep -c 'anthropic: api.anthropic.com')"
$vp revoke "$ph" >/dev/null
code=$($vp machine add smoke-client 127.0.0.1 | grep -m1 -oE 'vpe_[0-9a-f]+')
atok=$(mktemp -u)
check "machine client: vp enroll trades the code for this machine's token" "enrolled: this is machine smoke-client|vpm_|smoke-client" \
  "$(VP_TOKEN_FILE=$atok aw enroll "$code" | sed 's/ on http.*//')|$(head -c4 "$atok")|$(VP_TOKEN_FILE=$atok aw list --json | jq -r .machine)"
check "machine client: errors as JSON with --json" "broker_unreachable" "$(VP_BROKER=http://127.0.0.1:1 aw list --json 2>&1 >/dev/null | jq -r .error)"
$vp machine rm smoke-client >/dev/null; rm -f "$atok"
