if [[ -f .state/bao.env && ${VP_REAL_VAULT:-} != 1 ]]; then
  source .state/bao.env
  bao=$VAULT_CLI
  for s in smoke-bao-openai smoke-bao-stripe smoke-bao-aws; do $vp secret rm $s >/dev/null 2>&1; done
  $bao kv metadata delete -mount=secret fixture/aws >/dev/null 2>&1
  $vp connect rm gh-bao >/dev/null 2>&1
  bao_openai=$($bao kv get -mount=secret -field=api_key fixture/openai)
  mark=$(wc -l <.state/bao-audit.log)
  blist=$($vp store list vault 2>/dev/null)
  check "vault: vp store list names every path, by readable name, no values" \
    "vault:secret/fixture/openai	secret › fixture › openai	-|vault:secret/fixture/team/stripe	secret › fixture › team › stripe	-|0" \
    "$(grep '^vault:secret/fixture/' <<<"$blist" | paste -sd'|')|$(grep -c MOCK-bao <<<"$blist")"
  check "vault: listing only LISTs metadata, the server's audit log shows no secret read" "listed 0" \
    "$(tail -n +$((mark + 1)) .state/bao-audit.log | jq -r 'select(.type == "request") | "\(.request.operation) \(.request.path)"' |
      awk '/^list secret\/metadata\// {l++} / secret\/data\// {r++} END {print (l ? "listed" : "nothing listed"), r + 0}')"
  check "vault: a reference without a path, or with an empty field, is refused" "2" \
    "$(for r in vault:secret 'vault:secret/x#'; do $vp secret add smoke-bao-x "$r" 2>&1; done | grep -c 'looks like vault:MOUNT/PATH#FIELD')"
  $vp secret add smoke-bao-openai 'vault:secret/fixture/openai#api_key' >/dev/null
  ph=$($vp grant smoke-bao-openai --machine local --host httpbin.org --path '/anything/bao/*' 2>/dev/null | cut -d= -f2)
  check "vault: the proxy reads it with vault_kv and json_key" "1" \
    "$(grep -A3 'type: vault_kv' .state/iron-proxy.yaml | grep -A1 'path: "fixture/openai"' | grep -c 'json_key: "api_key"')"
  check "vault: placeholder swapped for the value in $VAULT_LABEL" "Bearer $bao_openai" "$(call GET https://httpbin.org/anything/bao/x "$ph")"
  $vp grant smoke-bao-openai --machine local --var SMOKE_BAO_TOKEN --mode passthrough >/dev/null 2>&1
  bao_aws_id=AKIAMOCKBAO$(openssl rand -hex 5 | tr a-f A-F | cut -c1-9) bao_aws_secret=MOCKbao$(openssl rand -hex 16)
  $bao kv put -mount=secret fixture/aws AccessKeyId="$bao_aws_id" SecretAccessKey="$bao_aws_secret" >/dev/null
  $vp secret add smoke-bao-aws vault:secret/fixture/aws >/dev/null
  ph_aws=$($vp grant smoke-bao-aws --machine local --provider aws --host httpbin.org 2>/dev/null | cut -d= -f2)
  check "vault: a whole-secret reference serves an AWS grant, re-signed with Vault's key pair" "$bao_aws_id valid" \
    "$(aws_call POST "$ph_aws" anything "$bao_aws_secret")"
  $vp revoke "$ph_aws" >/dev/null
  check "vault: passthrough hands the field's value to the program" "$bao_openai" \
    "$(echo 'SMOKE_BAO_TOKEN passthrough' | $vp run --schema /dev/stdin -- printenv SMOKE_BAO_TOKEN)"
  cat_bao=$(catalog)
  check "vault catalog: paths not added to vp are hidden; an added one only by its secret" "0|0|0" \
    "$(grep -c 'team/stripe' <<<"$cat_bao")|$(grep -c 'vault:secret/fixture/openai' <<<"$cat_bao")|$(grep -cF -e MOCK-bao -e "$bao_openai" <<<"$cat_bao")"
  check "vault: vp list --json hides paths not added to vp" "0" "$(away list --json | grep -c 'team/stripe')"
  check "vault ui: the page lists Vault paths with their store; health is fine" "vault vault:secret/fixture/team/stripe|Vault " \
    "$(uapi $ui/api/stores | jq -r '.fields[] | select(.name == "secret › fixture › team › stripe") | "\(.store) \(.ref)"')|$(uapi $ui/api/state | jq -r '.health.stores[] | select(.scheme == "vault") | "\(.name) \(.error)"')"
  check "vault ui: add a Vault field as a secret, as vp secret add would" '{"secret":"smoke-bao-stripe"}|smoke-bao-stripe	vault:secret/fixture/team/stripe#secret_key' \
    "$(uapi --data-urlencode name=smoke-bao-stripe --data-urlencode 'ref=vault:secret/fixture/team/stripe#secret_key' $ui/api/secret)|$($vp secret list | grep '^smoke-bao-stripe')"

  python3 fakes/mock-github.py 18779 12 & bmock=$!
  wait_until 5 port_up 18779
  VP_GITHUB_URL=http://127.0.0.1:18779 VP_GITHUB_API_URL=http://127.0.0.1:18779 $vp connect github gh-bao --client-id Iv1.mock --store vault >/dev/null 2>&1
  bstore=$(store_of gh-bao) n=$(vplines)
  bpath=${bstore#vault:secret/}
  bfield() { $bao kv get -mount=secret -field="$1" "$bpath" 2>&1; }
  check "vault oauth: oauth.tsv names a Vault item, not a token" "vault:secret/vp-oauth/gh-bao-" "${bstore:0:29}"
  item_tokens() { echo "$(bfield credential) $(bfield refresh_token) $($bao kv metadata get -mount=secret -format=json "$bpath" | jq -r .data.custom_metadata.vp)"; }
  check "vault oauth: both tokens in the item, from one renewal, marked as vp's" "ghu_mock_N ghr_mock_N oauth" "$(one_renewal item_tokens)"
  check "vault oauth: the secret is the item's credential field" "gh-bao	$bstore#credential" "$($vp secret list | grep '^gh-bao	')"
  check "vault oauth: listings never offer vp's items" "0" "$($vp store list vault 2>/dev/null | grep -c vp-oauth)"
  check "vault oauth: no OAuth token on the broker's disk" "0" "$(tokens_on_disk)"
  ph=$($vp grant gh-bao --machine local --host httpbin.org --path '/anything/baooauth/*' 2>/dev/null | cut -d= -f2)
  got=$(call GET https://httpbin.org/anything/baooauth/user "$ph")
  check "vault oauth: device-flow token swapped from Vault" "Bearer $(bfield credential)" "$got"
  logged 'refreshed gh-bao' "$n"
  now_access=$(bfield credential)
  check "vault oauth: vp serve renewed the tokens in Vault" "rotated" "$([[ $now_access =~ ^ghu_mock_([2-9]|[1-9][0-9])$ ]] && echo rotated || echo "$now_access")"
  got=$(call GET https://httpbin.org/anything/baooauth/user "$ph")
  check "vault oauth: the proxy swaps the renewed token" "Bearer $(bfield credential)" "$got"
  check "vault oauth: manual refresh works from the stored refresh token" "refreshed" "$($vp connect refresh gh-bao 2>&1 | grep -o refreshed)"
  n=$(vplines)
  mkdir -p .state/oauth-pending && printf 'ghu_mock_stale\tghr_mock_stale\tghr_mock_older\n' >.state/oauth-pending/gh-bao
  logged 'gh-bao: dropped a pending renewal' "$n"
  check "vault oauth: a stale pending renewal is dropped, Vault's pair kept" "dropped live" \
    "$(tail -n +$((n + 1)) .state/vp.log | grep 'gh-bao: dropped a pending renewal' >/dev/null && echo dropped) $([[ $(bfield credential) == ghu_mock_stale ]] && echo overwritten || echo live)"
  $vp revoke "$ph" >/dev/null
  $vp connect rm gh-bao >/dev/null
  check "vault oauth: vp connect rm deletes the Vault item" "gone" "$([[ $(bfield credential) == ghu_mock_* ]] && echo left || echo gone)"
  kill $bmock 2>/dev/null
  for s in smoke-bao-openai smoke-bao-stripe smoke-bao-aws; do $vp secret rm $s >/dev/null 2>&1; done
  $bao kv metadata delete -mount=secret fixture/aws >/dev/null 2>&1
else
  echo "SKIP  vault: no Vault dev server from start.sh (.state/bao.env), or VP_REAL_VAULT=1"
fi
