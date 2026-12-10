cli_var() { $vp grant mock-openai-key --machine local --host httpbin.org --path '/anything/names/*' --var "$1" 2>&1 >/dev/null | sed -n 1p; }
ui_var() { uapi -d "secret=mock-openai-key&machine=local&host=httpbin.org&path=/anything/names/*&var=$(jq -rn --arg v "$1" '$v|@uri')" $ui/api/grant | jq -r '.error // "ok"'; }
page_var() { node -e "$(sed -n '/^const RUN_VARS/,/^}/p' ../crates/vp/src/ui/app.js)
process.stdout.write(varProblem(process.argv[1]) || 'ok')" "$1"; }
agree=0 total=0
for v in Smoke_Name_9 lower_ok _X9 my.key 9LIVES A-B 'A B' HTTPS_PROXY no_proxy SSL_CERT_FILE VP_ANYTHING _ PPID UID \
  "$(printf 'A%.0s' {1..129})" "$(printf 'B%.0s' {1..128})" 'É' 'A=B'; do
  total=$((total + 1))
  c=$(cli_var "$v"); c=${c#vp: }; [[ $c == *created* || $c == 'revoked grant'* ]] && c=ok
  $vp list | awk -F'\t' -v v="$v" '$2 == "local" && $4 == v && $8 !~ /^(revoked|expired)$/ {print $1}' | while read -r id; do $vp revoke "$id" >/dev/null; done
  u=$(ui_var "$v")
  $vp list | awk -F'\t' -v v="$v" '$2 == "local" && $4 == v && $8 !~ /^(revoked|expired)$/ {print $1}' | while read -r id; do $vp revoke "$id" >/dev/null; done
  p=$(page_var "$v")
  if [[ $c == "$u" && $u == "$p" ]]; then agree=$((agree + 1)); else echo "  differs for ${v@Q}: cli '$c' | ui '$u' | page '$p'"; fi
done
check "names: vp grant, the owner page's API and its preview accept and refuse the same variable names, with the same words" "$total" "$agree"
check "names: an invalid --var is refused with a clear error, nothing stored" "1 0" \
  "$($vp grant mock-openai-key --machine local --host httpbin.org --var my.key 2>&1 | grep -c 'is not a valid variable name') $(awk -F'\t' '$5 == "my.key"' .state/grants.tsv | wc -l)"
printf 'MOCK-dot-key' >.state/vault/smoke-dot-key
$vp secret add my.key fixture:vault/smoke-dot-key >/dev/null
check "names: a secret whose name makes no variable needs --var" "1" \
  "$($vp grant my.key --machine local --host httpbin.org 2>&1 | grep -c 'secret my.key names no usable variable.*name one with --var')"
ph=$($vp grant my.key --machine local --host httpbin.org --path '/anything/names/*' --var lower_Dot_9 2>/dev/null | cut -d= -f2)
check "names: an accepted name reaches the program under vp run, in bash and sh" "$ph $ph" \
  "$(printf 'lower_Dot_9 proxy\n' >.state/names.schema; $vp run --schema .state/names.schema -- bash -c 'printf %s "$lower_Dot_9"'; echo -n ' '
     $vp run --schema .state/names.schema -- sh -c 'printf %s "$lower_Dot_9"')"
check "names: vp run's schema refuses what vp grant refuses" "1 1" \
  "$(echo 'my.key proxy' | $vp run --schema /dev/stdin -- true 2>&1 | grep -c 'not a valid variable name') $(echo 'HTTPS_PROXY proxy' | $vp run --schema /dev/stdin -- true 2>&1 | grep -c 'set by vp run itself')"
$vp secret rm my.key >/dev/null; rm -f .state/vault/smoke-dot-key
hijack_msg='changes what a program runs, loads or trusts, or where it connects'
hijack_names=$( { sed -n '/^pub const HIJACK_VARS/,/^];/p' ../crates/vp-machine/src/lib.rs | grep -o '"[A-Za-z0-9_]*"' | tr -d '"'
  grep '^pub const HIJACK_PREFIXES' ../crates/vp-machine/src/lib.rs | grep -o '"[A-Z0-9_]*"' | tr -d '"' | sed 's/$/X/'
  printf '%s\n' LD_PRELOAD DYLD_INSERT_LIBRARIES BASH_ENV path ld_preload node_options ALL_PROXY all_proxy FTP_PROXY socks_proxy \
    Cargo_Http_Proxy PYTHONSTARTUP RUBYOPT PERL5OPT GIT_SSH_COMMAND GIT_CONFIG_COUNT npm_config_registry XDG_CONFIG_HOME; } | sort -u)
hj_total=$(wc -l <<<"$hijack_names") hj_agree=0
while read -r v; do
  c=$(cli_var "$v"); p=$(page_var "$v")
  if [[ $c == *"$v $hijack_msg"* && $p == "$v $hijack_msg"* ]]; then hj_agree=$((hj_agree + 1)); else echo "  hijack name ${v@Q}: cli '$c' | page '$p'"; fi
done <<<"$hijack_names"
check "names: every loader, shell, runtime, compiler, git, TLS and proxy variable is refused, by vp grant and the page's preview alike" "$hj_total" "$hj_agree"
check "names: the owner page's API refuses them too, in any case" "5" \
  "$(for v in LD_PRELOAD bash_env NODE_OPTIONS all_proxy PYTHONPATH; do ui_var "$v"; done | grep -c "$hijack_msg")"
check "names: a passthrough grant can't hand a real value to LD_PRELOAD or BASH_ENV" "2" \
  "$(for v in LD_PRELOAD BASH_ENV; do $vp grant mock-webhook-secret --machine local --mode passthrough --var "$v" 2>&1; done | grep -c "$hijack_msg")"
check "names: vp run's schema refuses them too" "1" "$(echo 'NODE_OPTIONS passthrough' | $vp run --schema /dev/stdin -- true 2>&1 | grep -c "$hijack_msg")"
pt_msg='only names shaped like a credential may'
cli_pt() { $vp grant mock-webhook-secret --machine local --mode passthrough --var "$1" 2>&1 >/dev/null | sed -n 1p; }
page_pt() { node -e "$(sed -n '/^const RUN_VARS/,/^}/p' ../crates/vp/src/ui/app.js)
process.stdout.write(varProblem(process.argv[1]) || passthroughProblem(process.argv[1]) || 'ok')" "$1"; }
pt_agree=0 pt_total=0
for v in SMOKE_PT_PLAIN CARGO_TARGET_X86_64_UNKNOWN_LINUX_GNU_RUNNER DOTNET_STARTUP_HOOKS GTK_MODULES DATABASE_URL _KEY KEY Smoke_Pt_Key \
  smoke_pt_token SMOKE_PT_SECRET SMOKE_PT_PASSWORD SMOKE_PT_KEYS pip_index_url UV_DEFAULT_INDEX GOPROXY; do
  pt_total=$((pt_total + 1)); c=$(cli_pt "$v"); p=$(page_pt "$v")
  [[ $c == grant* ]] && $vp revoke "$(awk '{print $2}' <<<"$c")" >/dev/null
  if { [[ $c == grant* && $p == ok ]] || [[ $c == "vp: $p" && $p == *"$pt_msg"* ]]; }; then pt_agree=$((pt_agree + 1)); else echo "  passthrough name ${v@Q}: cli '$c' | page '$p'"; fi
done
check "passthrough names: vp grant and the page's preview agree on the credential shapes" "$pt_total" "$pt_agree"
check "passthrough names: anything else is refused, naming --unsafe-passthrough-name" "1 1 1" \
  "$(cli_pt CARGO_TARGET_X86_64_UNKNOWN_LINUX_GNU_RUNNER | grep -c -- '--unsafe-passthrough-name') $(cli_pt DATABASE_URL | grep -c "$pt_msg") $(cli_pt SMOKE_PT_KEYS | grep -c "$pt_msg")"
check "passthrough names: the owner page's API refuses them, and has no way to pass the override" "1 unknown field unsafe-passthrough-name" \
  "$(uapi -d 'secret=mock-webhook-secret&machine=local&mode=passthrough&var=SMOKE_PT_PLAIN' $ui/api/grant | jq -r .error | grep -c "$pt_msg") $(uapi -d 'secret=mock-webhook-secret&machine=local&mode=passthrough&var=SMOKE_PT_PLAIN&unsafe-passthrough-name=1' $ui/api/grant | jq -r .error)"
check "passthrough names: --unsafe-passthrough-name is refused for a proxied grant, and never lifts the hijack list" "1 1" \
  "$($vp grant mock-openai-key --machine local --host httpbin.org --var SMOKE_PT_PLAIN --unsafe-passthrough-name 2>&1 | grep -c 'is for passthrough grants') $($vp grant mock-webhook-secret --machine local --mode passthrough --var LD_PRELOAD --unsafe-passthrough-name 2>&1 | grep -c "$hijack_msg")"
pt_id=$($vp grant mock-webhook-secret --machine local --mode passthrough --var SMOKE_PT_PLAIN --unsafe-passthrough-name 2>&1 >/dev/null | awk '$1 == "grant" {print $2}')
check "passthrough names: with --unsafe-passthrough-name the owner's choice stands, recorded in grants.tsv" "$(cat .state/vault/mock-webhook-secret) unsafe-name" \
  "$(echo 'SMOKE_PT_PLAIN passthrough' | $vp run --schema /dev/stdin -- printenv SMOKE_PT_PLAIN) $(awk -F'\t' -v id="$pt_id" '$1 "" == id {print $15}' .state/grants.tsv)"
$vp revoke "$pt_id" >/dev/null
