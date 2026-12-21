export VP_FAKE_STORE_A=$PWD/.fake-stores/a VP_FAKE_STORE_B=$PWD/.fake-stores/b VP_OP=./fakes/fake-op VP_OP_VAULT=fixture-mock
[[ ${VP_REAL_BWS:-} == 1 ]] || export BWS_ACCESS_TOKEN=0.fake-bws-machine-account VP_BWS=$PWD/fakes/fake-bws VP_BWS_PROJECT=5f1c0a8e-1d2b-4c3d-8e4f-5a6b7c8d9e0f
fa=$VP_FAKE_STORE_A fb=$VP_FAKE_STORE_B
rm -rf "$fa"/* "$fb"/* "$fa/.fail-writes"
seed() { mkdir -p "$1/$(dirname "$2")"; printf '%s' "$3" >"$1/$2"; }
for x in a b; do
  d=.fake-stores/$x
  seed $d OpenAI/credential MOCK-fake$x-openai; seed $d "Prod DB/password" MOCK-fake$x-db; seed $d "Prod DB/port" 5432
  seed $d "Stripe ✨/live › secret key" MOCK-fake$x-stripe
done
seed "$fb" Other/password MOCK-fakeb-other
python3 fakes/mock-github.py 18779 8 >/dev/null 2>&1 & swmock=$!
wait_until 5 port_up 18779
$vp store use op >/dev/null
$vp secret add sw-openai op:op://fixture-mock/OpenAI/credential >/dev/null
$vp secret add sw-db 'op:op://fixture-mock/Prod DB/password' >/dev/null
VP_GITHUB_URL=http://127.0.0.1:18779 VP_GITHUB_API_URL=http://127.0.0.1:18779 $vp connect github gh-sw --client-id Iv1.mock >/dev/null 2>&1
ph=$($vp grant sw-openai --machine local --host httpbin.org --path '/anything/switch/*' --var SW_OPENAI --ttl 4h 2>/dev/null | cut -d= -f2)
gh_ph=$($vp grant gh-sw --machine local --host httpbin.org --path '/anything/swgh/*' --var SW_GH --ttl 4h 2>/dev/null | cut -d= -f2)
$vp grant sw-db --machine local --mode passthrough --var SW_DB_PASSWORD --ttl 4h >/dev/null 2>&1
printf 'SW_OPENAI proxy\nSW_GH proxy\nSW_DB_PASSWORD passthrough\n' >.state/switch.schema
printf 'SW_OPENAI proxy\n' >.state/switch-loop.schema
srun() { $vp run --schema .state/switch.schema -- "$@"; }
grants_now() { $vp list --json | jq -c '[.grants[] | select(.secret | startswith("sw-") or . == "gh-sw") | {grant_id, secret, var, rules, expires_at, status}]'; }
machines_now() { sha256sum <.state/machines.tsv; }
before_grants=$(grants_now) before_machines=$(machines_now)
check "store switch: starts in 1Password" "op:op://fixture-mock/OpenAI/credential" "$($vp secret list | awk -F'\t' '$1 == "sw-openai" {print $2}')"
rm -f .state/switch-stop
loop_saw() { for _ in $(seq 60); do grep -q "MOCK-$1" /tmp/vp-switch-loop && return; sleep 0.5; done; }
$vp run --schema .state/switch-loop.schema -- bash -c 'for i in $(seq 200); do [[ -e .state/switch-stop ]] && break
    for t in 1 2 3; do o=$(curl -s -w "\n%{http_code}" -H "Authorization: Bearer $SW_OPENAI" https://httpbin.org/anything/switch/loop); [[ ${o##*$'"'\n'"'} == 429 ]] || break; sleep 2; done
    c=${o##*$'"'\n'"'}; if [[ $c == 200 ]]; then jq -r ".received.Authorization | @base64d | @base64d" <<<"${o%$'"'\n'"'*}"; else echo "HTTP $c $(jq -r .error <<<"${o%$'"'\n'"'*}" 2>/dev/null)"; fi; sleep 0.7; done' >/tmp/vp-switch-loop 2>&1 & loop=$!

$vp secret add sw-gone op:op://fixture-mock/OpenAI/username >/dev/null
check "store switch: a secret with no match in the target store is refused, nothing changes" "1 op:op://fixture-mock/OpenAI/credential" \
  "$($vp store switch fakea 2>&1 | grep -c 'no field matching sw-gone (op://fixture-mock/OpenAI/username)') $($vp secret list | awk -F'\t' '$1 == "sw-openai" {print $2}')"
$vp secret rm sw-gone >/dev/null
out=$($vp store switch fakea 2>&1)
check "store switch 1Password -> A: secrets matched by item and field, the connection moved" "2 1 1" \
  "$(grep -c '^secret sw-' <<<"$out") $(grep -c '^connection gh-sw' <<<"$out") $(grep -c '^switched to Fake store A' <<<"$out")"
check "store switch: secrets now name store A" "fakea:OpenAI/credential|fakea:Prod DB/password" \
  "$($vp secret list | awk -F'\t' '$1 ~ /^sw-/ {print $2}' | sort | paste -sd'|')"
check "store switch: the same placeholder now swaps store A's value" "Bearer MOCK-fakea-openai" "$(call GET https://httpbin.org/anything/switch/x "$ph")"
check "store switch: passthrough reads store A" "MOCK-fakea-db" "$(srun printenv SW_DB_PASSWORD)"
fresh_swap() {
  local before got; before=$($1); got=$(call GET https://httpbin.org/anything/swgh/x "$gh_ph")
  [[ $got == "Bearer $before" || $got == "Bearer $($1)" ]] && echo ok || echo "$got (store: $before)"
}
sw_item() { awk -F'\t' '$1 == "gh-sw" {print $5}' .state/oauth.tsv; }
item=$(sw_item); item=${item#fakea:}
check "store switch: the OAuth tokens are in a store A item, the 1Password item is gone" "fakea:vp-oauth-gh-sw 0" \
  "$(sw_item | cut -c1-20) $(cat .fake-op/items/*.json 2>/dev/null | jq -r .title | grep -c '^vp-oauth-gh-sw$')"
check "store switch: the connection's placeholder swaps the token from store A" "Bearer $(cat "$fa/$item/credential")" "$(call GET https://httpbin.org/anything/swgh/x "$gh_ph")"
t0=$(cat "$fa/$item/credential")
for _ in $(seq 40); do [[ $(cat "$fa/$item/credential") != "$t0" ]] && break; sleep 0.5; done
check "store switch: vp serve renews the connection in store A" "renewed" "$([[ $(cat "$fa/$item/credential") != "$t0" ]] && echo renewed)"
sleep 1.5
check "store switch: the renewed token swaps" "Bearer $(cat "$fa/$item/credential")" "$(call GET https://httpbin.org/anything/swgh/x "$gh_ph")"

loop_saw fakea
check "store switch A -> B: --map names a field with another name" "switched to Fake store B" \
  "$($vp store switch fakeb --map sw-db=Other/password 2>&1 | grep -o '^switched to Fake store B')"
check "store switch: the same placeholder swaps store B's value" "Bearer MOCK-fakeb-openai" "$(call GET https://httpbin.org/anything/switch/x "$ph")"
check "store switch: passthrough reads store B, from the --map field" "MOCK-fakeb-other" "$(srun printenv SW_DB_PASSWORD)"
check "store switch: store A's OAuth item is gone, B's swaps" "0 Bearer $(cat "$fb/$(sw_item | cut -d: -f2)/credential")" \
  "$(ls "$fa" | grep -c vp-oauth) $(call GET https://httpbin.org/anything/swgh/x "$gh_ph")"
loop_saw fakeb
check "ui: every connected store, B active" "op false|fakea false|fakeb true" \
  "$(curl -s -H "Authorization: Bearer $(cat .state/ui-token)" http://127.0.0.1:9095/api/state | jq -r '.health.stores[] | select(.scheme | test("^(op|fake.)$")) | "\(.scheme) \(.active)"' | paste -sd'|')"

$vp store switch op --map sw-db='op://fixture-mock/Prod DB/password' >/dev/null 2>&1
check "store switch B -> 1Password: back where it started, tokens in a 1Password item" "op:op://fixture-mock/OpenAI/credential op://fixture-mock/" \
  "$($vp secret list | awk -F'\t' '$1 == "sw-openai" {print $2}') $(sw_item | cut -c1-18)"
check "store switch: renews from 1Password again" "refreshed" "$($vp connect refresh gh-sw 2>&1 | grep -o refreshed)"

[[ ${VP_REAL_OP:-} == 1 ]] || {
  settings=.state/setup/stores.env
  kept_settings=$(cat "$settings" 2>/dev/null || true)
  mkdir -p .state/setup && printf 'VP_OP_VAULT=fixture-mock\n' >>"$settings"
  op_vault_items() { jq -r "select(.title == \"vp-oauth-gh-sw\") | .vault.name" .fake-op/items/*.json 2>/dev/null | sort | paste -sd' ' -; }
  check "store switch --vault: a vault the installer set is refused, nothing changes" "1 fixture-mock" \
    "$($vp store switch op --vault fixture-next 2>&1 | grep -c 'install line') $(op_vault_items)"
  out=$(env -u VP_OP_VAULT $vp store switch op --vault fixture-next 2>&1)
  check "store switch --vault: 1Password secrets move to the new vault by item and field, the connection with them" \
    "switched to 1Password (fixture-next)|op:op://fixture-next/OpenAI/credential|op:op://fixture-next/Prod DB/password|op://fixture-next/|fixture-next|VP_OP_VAULT=fixture-next" \
    "$(grep -o '^switched to 1Password (fixture-next)' <<<"$out" || echo "$out" | tail -1)|$($vp secret list | awk -F'\t' '$1 == "sw-openai" || $1 == "sw-db" {print $2}' | paste -sd'|')|$(sw_item | cut -c1-18)|$(op_vault_items)|$(grep '^VP_OP_VAULT=' "$settings")"
  check "store switch --vault: the connection renews in the new vault" "refreshed" "$(env -u VP_OP_VAULT $vp connect refresh gh-sw 2>&1 | grep -o refreshed)"
  out=$(env -u VP_OP_VAULT $vp store switch op 2>&1)
  check "store switch: run again, nothing is left in the old vault" "switched to 1Password (fixture-next): 0 secret(s) and 0 connection(s) moved" "$(grep -o '^switched.*connection(s) moved' <<<"$out")"
  out=$(env -u VP_OP_VAULT $vp store switch op --vault fixture-mock 2>&1)
  check "store switch --vault: back to the first vault" "switched op:op://fixture-mock/OpenAI/credential fixture-mock" \
    "$(grep -o '^switched' <<<"$out") $($vp secret list | awk -F'\t' '$1 == "sw-openai" {print $2}') $(op_vault_items)"
  page_state() { curl -s -H "Authorization: Bearer $(cat .state/ui-token)" http://127.0.0.1:9095/api/state | jq -r '.health.stores[] | select(.scheme == "op") | "\(.tokens) \(.unmoved)"'; }
  printf 'VP_OP_TOKENS_VAULT=fixture-next\n' >>"$settings"
  check "tokens vault: once set, the page counts the connection outside it" "fixture-next 1" "$(page_state)"
  out=$(curl -s -H "Authorization: Bearer $(cat .state/ui-token)" -X POST http://127.0.0.1:9095/api/oauth/move)
  check "tokens vault: the page moves the connection into it, the keys stay, the old item is deleted" \
    "moved 1 connection(s) into 1Password (fixture-mock)|op://fixture-next/|fixture-next|op:op://fixture-mock/OpenAI/credential|fixture-next 0" \
    "$(jq -r '.lines[-1]' <<<"$out")|$(sw_item | cut -c1-18)|$(op_vault_items)|$($vp secret list | awk -F'\t' '$1 == "sw-openai" {print $2}')|$(page_state)"
  check "tokens vault: the connection renews there" "refreshed" "$(env -u VP_OP_VAULT $vp connect refresh gh-sw 2>&1 | grep -o refreshed)"
  check "tokens vault: listings never offer it" "0" "$($vp store list op 2>/dev/null | grep -c fixture-next)"
  out=$(env -u VP_OP_VAULT $vp store switch op --vault fixture-next 2>&1; env -u VP_OP_VAULT $vp store switch op --vault fixture-mock 2>&1)
  check "tokens vault: moving the keys to another vault and back leaves the tokens where they are" \
    "2 secret(s) and 0 connection(s) moved|2 secret(s) and 0 connection(s) moved|op://fixture-next/" \
    "$(grep -o '[0-9]* secret(s) and [0-9]* connection(s) moved' <<<"$out" | paste -sd'|')|$(sw_item | cut -c1-18)"
  sed -i '/^VP_OP_TOKENS_VAULT=/d' "$settings"
  out=$(env -u VP_OP_VAULT $vp connect move 2>&1)
  check "tokens vault: unset, vp connect move brings the connection back beside the keys" "op://fixture-mock/ fixture-mock" "$(sw_item | cut -c1-18) $(op_vault_items)"
  if [[ $kept_settings ]]; then printf '%s\n' "$kept_settings" >"$settings"; else rm -f "$settings"; fi
}
page_switch() { curl -s -H "Authorization: Bearer $(cat .state/ui-token)" --data-urlencode "store=$1" --data-urlencode "vault=$2" --data-urlencode "dry_run=$3" http://127.0.0.1:9095/api/store/switch; }
check "ui: the page previews a switch to another store, and nothing changes" "secret sw-openai: op://fixture-mock/OpenAI/credential -> fakea:OpenAI/credential|connection gh-sw: its tokens move into a new Fake store A item|dry run: nothing changed op:op://fixture-mock/OpenAI/credential" \
  "$(page_switch fakea '' 1 | jq -r '.lines[] | select(startswith("secret sw-openai") or startswith("connection gh-sw") or startswith("dry run"))' | paste -sd'|') $($vp secret list | awk -F'\t' '$1 == "sw-openai" {print $2}')"
[[ ${VP_REAL_OP:-} == 1 ]] || check "ui: the page refuses a new vault for a 1Password the installer set" "1" "$(page_switch op fixture-next '' | jq -r .error | grep -c 'install line')"

if [[ ${VP_REAL_BWS:-} == 1 ]]; then
  bws_fields=$($vp store list bws 2>/dev/null)
  bws_a=$(awk -F'\t' '$2 == "VP_TESTING › ANTHROPIC_API_KEY" {sub(/^bws:/, "", $1); print $1}' <<<"$bws_fields")
  bws_s=$(awk -F'\t' '$2 == "VP_TESTING › SendGrid ✨ live" {sub(/^bws:/, "", $1); print $1}' <<<"$bws_fields")
  if [[ ! $bws_a =~ ^[0-9a-f-]{36}$ || ! $bws_s =~ ^[0-9a-f-]{36}$ ]]; then
    echo "FAIL  store switch: real testing project needs exactly one ANTHROPIC_API_KEY and SendGrid ✨ live"
    exit 3
  fi
  if [[ $(${VP_BWS:-bws} secret get "$bws_a" | jq -r .value) != sk-MOCK-bws-anthropic || $(${VP_BWS:-bws} secret get "$bws_s" | jq -r .value) != MOCK-bws-sendgrid ]]; then
    echo "FAIL  store switch: real testing project fixtures must contain only the approved dummy values"
    exit 3
  fi
else
  bws_a=b1a2c3d4-0001-4a5b-8c6d-7e8f9a0b1c2d bws_s=b1a2c3d4-0002-4a5b-8c6d-7e8f9a0b1c2d
fi
op_rows=$($vp secret list | awk -F'\t' '$2 ~ /^op:op:\/\// && $1 != "gh-sw"')
to_bws=() back=()
while IFS=$'\t' read -r n src; do
  to_bws+=(--map "$n=$([[ $n == sw-openai ]] && echo $bws_a || echo $bws_s)"); back+=(--map "$n=${src#op:}")
done <<<"$op_rows"
check "store switch 1Password -> Bitwarden: every secret by --map, the connection moved" "switched to Bitwarden" \
  "$($vp store switch bws "${to_bws[@]}" 2>&1 | grep -o '^switched to Bitwarden')"
bws_val() { ${VP_BWS:-bws} secret get "$1" | jq -r .value; }
check "store switch: the same placeholder swaps the Bitwarden value" "Bearer $(bws_val $bws_a)" "$(call GET https://httpbin.org/anything/switch/x "$ph")"
check "store switch: passthrough reads Bitwarden" "$(bws_val $bws_s)" "$(srun printenv SW_DB_PASSWORD)"
bitem=$(sw_item); bitem=${bitem#bws:}
bws_tok() { bws_val "$bitem" | jq -r .credential; }
check "store switch: the OAuth tokens are in a Bitwarden secret, the 1Password item is gone" "1 0" \
  "$([[ $bitem =~ ^[0-9a-f-]{36}$ ]] && echo 1 || echo "$bitem") $(cat .fake-op/items/*.json 2>/dev/null | jq -r .title | grep -c '^vp-oauth-gh-sw$')"
t0=$(bws_val "$bitem" | jq -r .credential)
check "store switch: the connection's placeholder swaps its token from Bitwarden" "ok" "$(fresh_swap bws_tok)"
check "aws grant: a source that picks one field of a JSON secret is refused" "1" \
  "$($vp grant gh-sw --machine local --provider aws --host httpbin.org 2>&1 | grep -c 'needs the whole JSON secret')"
for _ in $(seq 40); do [[ $(bws_val "$bitem" | jq -r .credential) != "$t0" ]] && break; sleep 0.5; done
check "store switch: vp serve renews the connection in Bitwarden" "renewed" "$([[ $(bws_val "$bitem" | jq -r .credential) != "$t0" ]] && echo renewed)"
loop_saw bws
check "store switch Bitwarden -> 1Password: back by --map, tokens in a 1Password item, the Bitwarden secret gone" \
  "switched op://fixture-mock/ 1" \
  "$($vp store switch op "${back[@]}" 2>&1 | grep -o '^switched') $(sw_item | cut -c1-18) $(${VP_BWS:-bws} secret get "$bitem" 2>&1 | grep -c 'Resource not found')"
check "store switch: every 1Password secret is back where it was" "$op_rows" "$($vp secret list | awk -F'\t' '$2 ~ /^op:op:\/\// && $1 != "gh-sw"')"
if [[ -f .state/bao.env && ${VP_REAL_VAULT:-} != 1 ]]; then
  source .state/bao.env
  bao=$VAULT_CLI
  $bao kv put -mount=secret OpenAI credential=MOCK-bao-sw-openai >/dev/null
  $bao kv put -mount=secret "Prod DB" password=MOCK-bao-sw-db port=5432 >/dev/null
  $bao kv put -mount=secret "Stripe ✨/live" "secret key=MOCK-bao-sw-stripe" >/dev/null
  op_rows=$($vp secret list | awk -F'\t' '$2 ~ /^op:op:\/\// && $1 != "gh-sw"')
  out=$($vp store switch vault 2>&1)
  check "store switch 1Password -> Vault: secrets matched by item and field, the connection moved" \
    "switched to Vault|vault:secret/OpenAI#credential|vault:secret/Prod DB#password" \
    "$(grep -o '^switched to Vault' <<<"$out" || echo "$out" | tail -1)|$($vp secret list | awk -F'\t' '$1 == "sw-openai" || $1 == "sw-db" {print $2}' | paste -sd'|')"
  check "store switch: the same placeholder swaps Vault's value" "Bearer MOCK-bao-sw-openai" "$(call GET https://httpbin.org/anything/switch/x "$ph")"
  check "store switch: passthrough reads Vault" "MOCK-bao-sw-db" "$(srun printenv SW_DB_PASSWORD)"
  vpath=$(sw_item); vpath=${vpath#vault:secret/}
  vtok() { $bao kv get -mount=secret -field=credential "$vpath" 2>&1; }
  check "store switch: the OAuth tokens are in a Vault item, the 1Password item is gone" "vault:secret/vp-oauth/gh-sw- 0" \
    "$(sw_item | cut -c1-28) $(cat .fake-op/items/*.json 2>/dev/null | jq -r .title | grep -c '^vp-oauth-gh-sw$')"
  t0=$(vtok)
  check "store switch: the connection's placeholder swaps its token from Vault" "ok" "$(fresh_swap vtok)"
  for _ in $(seq 40); do [[ $(vtok) != "$t0" ]] && break; sleep 0.5; done
  check "store switch: vp serve renews the connection in Vault" "renewed" "$([[ $(vtok) != "$t0" ]] && echo renewed)"
  loop_saw bao-sw
  check "store switch Vault -> 1Password: back by name, tokens in a 1Password item, the Vault item gone" \
    "switched op://fixture-mock/ gone" \
    "$($vp store switch op 2>&1 | grep -o '^switched') $(sw_item | cut -c1-18) $([[ $(vtok) == ghu_mock_* ]] && echo left || echo gone)"
  check "store switch: every 1Password secret is back where it was" "$op_rows" "$($vp secret list | awk -F'\t' '$2 ~ /^op:op:\/\// && $1 != "gh-sw"')"
  for x in OpenAI "Prod DB" "Stripe ✨/live"; do $bao kv metadata delete -mount=secret "$x" >/dev/null; done
fi
if [[ -f fakes/mock-aws-sm.env ]]; then
  ( source fakes/mock-aws-sm.env
    sm() { $VP_AWS secretsmanager "$@" --output json; }
    for n in OpenAI ProdDB; do sm delete-secret --secret-id $n --force-delete-without-recovery >/dev/null 2>&1; done
    sm create-secret --name OpenAI --secret-string '{"credential":"MOCK-aws-sw-openai"}' >/dev/null
    sm create-secret --name ProdDB --secret-string '{"password":"MOCK-aws-sw-db"}' >/dev/null )
  source fakes/mock-aws-sm.env
  aws_val() { $VP_AWS secretsmanager get-secret-value --secret-id "$1" --query SecretString --output text 2>&1; }
  op_rows=$($vp secret list | awk -F'\t' '$2 ~ /^op:op:\/\// && $1 != "gh-sw"')
  to_aws=() back=()
  while IFS=$'\t' read -r n src; do
    case $n in sw-openai) ;; sw-db) to_aws+=(--map "$n=ProdDB#password") ;; *) to_aws+=(--map "$n=fixture/stripe#secret_key") ;; esac
    [[ $n == sw-openai ]] || back+=(--map "$n=${src#op:}")
  done <<<"$op_rows"
  out=$($vp store switch aws "${to_aws[@]}" 2>&1)
  check "store switch 1Password -> AWS: OpenAI matched by name, the rest by --map, the connection moved" \
    "switched to AWS|aws:OpenAI#credential|aws:ProdDB#password" \
    "$(grep -o '^switched to AWS' <<<"$out" || echo "$out" | tail -1)|$($vp secret list | awk -F'\t' '$1 == "sw-openai" || $1 == "sw-db" {print $2}' | paste -sd'|')"
  check "store switch: the same placeholder swaps the AWS value" "Bearer MOCK-aws-sw-openai" "$(call GET https://httpbin.org/anything/switch/x "$ph")"
  check "store switch: passthrough reads AWS" "MOCK-aws-sw-db" "$(srun printenv SW_DB_PASSWORD)"
  aitem=$(sw_item); aitem=${aitem#aws:}
  atok() { aws_val "$aitem" | jq -r .credential 2>/dev/null; }
  check "store switch: the OAuth tokens are in an AWS secret, the 1Password item is gone" "vp-oauth-gh-sw- 0" \
    "$(cut -c1-15 <<<"$aitem") $(cat .fake-op/items/*.json 2>/dev/null | jq -r .title | grep -c '^vp-oauth-gh-sw$')"
  t0=$(atok)
  check "store switch: the connection's placeholder swaps its token from AWS" "ok" "$(fresh_swap atok)"
  for _ in $(seq 40); do [[ $(atok) != "$t0" ]] && break; sleep 0.5; done
  check "store switch: vp serve renews the connection in AWS" "renewed" "$([[ $(atok) != "$t0" ]] && echo renewed)"
  loop_saw aws-sw
  check "store switch AWS -> 1Password: OpenAI back by name, the rest by --map, the AWS secret gone" \
    "switched op://fixture-mock/ gone" \
    "$($vp store switch op "${back[@]}" 2>&1 | grep -o '^switched') $(sw_item | cut -c1-18) $([[ $(atok) == ghu_mock_* ]] && echo left || echo gone)"
  check "store switch: every 1Password secret is back where it was" "$op_rows" "$($vp secret list | awk -F'\t' '$2 ~ /^op:op:\/\// && $1 != "gh-sw"')"
  for n in OpenAI ProdDB; do $VP_AWS secretsmanager delete-secret --secret-id $n --force-delete-without-recovery >/dev/null 2>&1; done
fi
check "store switch: grants (IDs, rules, expiries) and machine tokens never changed" "same same" \
  "$([[ $(grants_now) == "$before_grants" ]] && echo same) $([[ $(machines_now) == "$before_machines" ]] && echo same)"
touch .state/switch-stop; wait $loop; rm -f .state/switch-stop
check "store switch: the program running through every switch never failed, and saw every store" \
  "0 yes yes" "$(grep -cv -e '^Bearer \(sk-\)\?MOCK-' -e '^HTTP 503 credential_store_unavailable$' /tmp/vp-switch-loop) $(grep -q fakea /tmp/vp-switch-loop && echo yes) $(grep -q fakeb /tmp/vp-switch-loop && echo yes)"
check "store switch: it saw Bitwarden's value too" "yes" "$(grep -q MOCK-bws /tmp/vp-switch-loop && echo yes)"
[[ ! -f fakes/mock-aws-sm.env ]] || check "store switch: it saw AWS's value too" "yes" "$(grep -q MOCK-aws-sw /tmp/vp-switch-loop && echo yes)"
[[ ! -f .state/bao.env || ${VP_REAL_VAULT:-} == 1 ]] || check "store switch: it saw Vault's value too" "yes" "$(grep -q MOCK-bao-sw /tmp/vp-switch-loop && echo yes)"
op_items() { cat .fake-op/items/*.json 2>/dev/null | jq -r .title | grep -c '^vp-oauth-gh-sw$'; }
oauth_items() { ls "$1" | grep -c '^vp-oauth-'; }
down() { VP_MGMT=127.0.0.1:1 "$@"; }
out=$(down $vp store switch fakea 2>&1)
check "store switch: a reload that fails after the cutover is reported, the broker's records name store A, the old 1Password item is kept" "1 fakea: 1" "$(grep -c 'NOT live' <<<"$out") $(sw_item | cut -c1-6) $(op_items)"
out=$($vp store switch fakea 2>&1)
check "store switch: running it again once the reload works deletes the old 1Password item" "switched to Fake store A 0 0" "$(grep -o '^switched to Fake store A' <<<"$out") $(op_items) $(ls .state | grep -c '^oauth-old')"
VP_GITHUB_URL=http://127.0.0.1:18779 VP_GITHUB_API_URL=http://127.0.0.1:18779 $vp connect github gh-sw2 --client-id Iv1.mock >/dev/null 2>&1
second=$(awk -F'\t' '$1 == "gh-sw2" {print $5}' .state/oauth.tsv); second=${second#fakea:}
rm -f "$fa/$second/refresh_token"
out=$($vp store switch fakeb 2>&1)
check "store switch: a connection that cannot be copied stops the switch, and the copy already made of another is deleted" "refused 0 fakea:|fakea:" "$(grep -qi 'refresh_token' <<<"$out" && echo refused) $(oauth_items "$fb") $(awk -F'\t' '$1 ~ /^gh-sw2?$/ {print substr($5, 1, 6)}' .state/oauth.tsv | paste -sd'|')"
$vp connect rm gh-sw2 >/dev/null 2>&1
out=$(down $vp store switch fakeb 2>&1)
check "store switch A -> B with the reload down: store A's item is kept" "1 fakeb:" "$(oauth_items "$fa") $(sw_item | cut -c1-6)"
echo 1 >"$fa/.fail-writes"
out=$($vp store switch fakeb 2>&1)
check "store switch: a failed delete of the old item is reported and the item stays" "1 1" "$(grep -c 'delete it by hand' <<<"$out") $(oauth_items "$fa")"
out=$($vp store switch fakeb 2>&1)
check "store switch: the next run deletes it" "switched to Fake store B 0 0" \
  "$(grep -o '^switched to Fake store B' <<<"$out") $(oauth_items "$fa") $(ls .state | grep -c '^oauth-old')"
$vp store switch op --map sw-db='op://fixture-mock/Prod DB/password' >/dev/null 2>&1
check "store switch: back in 1Password after the failure cases" "op://fixture-mock/ 0 0" "$(sw_item | cut -c1-18) $(oauth_items "$fa") $(oauth_items "$fb")"
down $vp store switch fakea >/dev/null 2>&1
for f in .fake-op/items/*.json; do [[ $(jq -r .title "$f") == vp-oauth-gh-sw ]] && rm "$f"; done
out=$($vp store switch fakea 2>&1)
check "store switch: an old item already deleted by hand is not reported again" "0 0 switched to Fake store A" \
  "$(grep -c 'delete it by hand' <<<"$out") $(ls .state | grep -c '^oauth-old') $(grep -o '^switched to Fake store A' <<<"$out")"
$vp store switch op --map sw-db='op://fixture-mock/Prod DB/password' >/dev/null 2>&1
for id in $(jq -r '.[].grant_id' <<<"$before_grants"); do $vp revoke "$id" >/dev/null 2>&1; done
$vp connect rm gh-sw >/dev/null 2>&1; $vp secret rm sw-openai >/dev/null; $vp secret rm sw-db >/dev/null
kill $swmock 2>/dev/null
rm -rf "$fa"/* "$fb"/*
