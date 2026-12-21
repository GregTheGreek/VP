if [[ ${VP_REAL_BWS:-} == 1 ]]; then
  real_bws=1
else
  real_bws=''
  export BWS_ACCESS_TOKEN=0.fake-bws-machine-account VP_BWS=$PWD/fakes/fake-bws VP_BWS_PROJECT=5f1c0a8e-1d2b-4c3d-8e4f-5a6b7c8d9e0f
  rm -f .fake-bws/fail-writes .fake-bws/token
fi
bwsget() { ${VP_BWS:-bws} secret get "$1" 2>&1 | jq -r '.value // empty'; }
bws_anthropic=b1a2c3d4-0001-4a5b-8c6d-7e8f9a0b1c2d bws_sendgrid=b1a2c3d4-0002-4a5b-8c6d-7e8f9a0b1c2d
bws_list=$($vp store list bws 2>/dev/null)
bws_project_name=fixture-mock
if [[ $real_bws ]]; then
  bws_project_name=VP_TESTING
  bws_anthropic=$(awk -F'\t' '$2 == "VP_TESTING › ANTHROPIC_API_KEY" {sub(/^bws:/, "", $1); print $1}' <<<"$bws_list")
  bws_sendgrid=$(awk -F'\t' '$2 == "VP_TESTING › SendGrid ✨ live" {sub(/^bws:/, "", $1); print $1}' <<<"$bws_list")
  if [[ ! $bws_anthropic =~ ^[0-9a-f-]{36}$ || ! $bws_sendgrid =~ ^[0-9a-f-]{36}$ ]]; then
    echo "FAIL  bws: real testing project needs exactly one ANTHROPIC_API_KEY and SendGrid ✨ live"
    exit 3
  fi
  check "bws: real fixture is the approved Anthropic dummy" "yes" "$([[ $(bwsget "$bws_anthropic") == sk-MOCK-bws-anthropic ]] && echo yes)"
  check "bws: real fixture is the approved SendGrid dummy" "yes" "$([[ $(bwsget "$bws_sendgrid") == MOCK-bws-sendgrid ]] && echo yes)"
  ((fail == 0)) || exit 3
fi
check "bws: vp store list names the project's secrets by ID and project › key" \
  "$(printf 'bws:%s\t%s › ANTHROPIC_API_KEY\nbws:%s\t%s › SendGrid ✨ live\n' "$bws_anthropic" "$bws_project_name" "$bws_sendgrid" "$bws_project_name" | sort | paste -sd'|')" \
  "$(grep '^bws:' <<<"$bws_list" | cut -f1,2 | sort | paste -sd'|')"
check "bws: no values, no other project, no empty secret" "0" "$(grep -c -e MOCK-bws -e OTHER_TEAM -e EMPTY_PLACEHOLDER <<<"$bws_list")"
check "bws: a reference that isn't a secret ID is refused, saying what one looks like" "1" \
  "$($vp secret add smoke-bws-bad bws:ANTHROPIC_API_KEY 2>&1 | grep -c 'a Bitwarden reference is a secret.s ID, bws:<uuid>')"
$vp secret add smoke-bws-anthropic bws:$bws_anthropic >/dev/null
ph=$($vp grant smoke-bws-anthropic --machine local --host httpbin.org --path '/anything/bws/*' 2>/dev/null | cut -d= -f2)
check "bws: the proxy reads it with its bitwarden source" "1" "$(grep -cF "secret_id: \"$bws_anthropic\"" .state/iron-proxy.yaml)"
check "bws: the proxy swaps the Bitwarden value in" "Bearer $(bwsget $bws_anthropic)" "$(call GET https://httpbin.org/anything/bws/x "$ph")"
check "bws: agent env holds only the placeholder" "0" "$($vp run -- env | grep -cF -- "$(bwsget $bws_anthropic)")"
cat_bws=$(catalog | tail -n +2)
check "bws catalog: a secret not added to vp is hidden from agents" "0" "$(grep -c -e "$bws_sendgrid" -e SendGrid <<<"$cat_bws")"
check "bws catalog: an added one shows by its secret name only" "granted 0" \
  "$(grep -c '^smoke-bws-anthropic	granted as' <<<"$cat_bws" | sed 's/1/granted/') $(grep -c "$bws_anthropic" <<<"$cat_bws")"
check "bws vp list: secrets not added to vp are hidden" "0" "$(away list --json | grep -c -e "$bws_sendgrid" -e SendGrid)"
check "bws ui: the page lists Bitwarden secrets by readable name, no values" "bws:$bws_sendgrid 0" \
  "$(uapi $ui/api/stores | tee /tmp/bws-ui | jq -r --arg name "$bws_project_name › SendGrid ✨ live" '.fields[] | select(.store == "bws" and .name == $name) | .ref') $(grep -c MOCK-bws /tmp/bws-ui)"
check "bws ui: add a Bitwarden secret from the page" '{"secret":"smoke-ui-bws"}' \
  "$(uapi --data-urlencode name=smoke-ui-bws --data-urlencode "ref=bws:$bws_sendgrid" $ui/api/secret)"
check "bws ui: saved as vp secret add would" "smoke-ui-bws	bws:$bws_sendgrid" "$($vp secret list | grep '^smoke-ui-bws')"
check "bws ui health: Bitwarden connected, its project, no error" "Bitwarden $VP_BWS_PROJECT " \
  "$(uapi $ui/api/state | jq -r '.health.stores[] | select(.scheme == "bws") | "\(.name) \(.label) \(.error)"')"
if [[ ! $real_bws ]]; then
  echo revoked >.fake-bws/token
  check "bws: a revoked machine account fails loudly, naming no value" "1 0" \
    "$($vp store list bws 2>&1 | tee /tmp/bws-err | grep -c 'bws project get. failed: .*revoked') $(grep -c MOCK-bws /tmp/bws-err)"
  rm -f .fake-bws/token
fi
$vp revoke "$ph" >/dev/null
$vp secret rm smoke-ui-bws >/dev/null; $vp secret rm smoke-bws-anthropic >/dev/null

life=8
python3 fakes/mock-github.py 18778 $life & mock=$!
wait_until 5 port_up 18778
VP_GITHUB_URL=http://127.0.0.1:18778 VP_GITHUB_API_URL=http://127.0.0.1:18778 \
  $vp connect github gh-bws --client-id Iv1.mock --store bws >/tmp/bws-connect 2>&1
item=$(awk -F'\t' '$1 == "gh-bws" {print $5}' .state/oauth.tsv); item=${item#bws:}
check "bws oauth: oauth.tsv names a Bitwarden secret, not a token" "1" "$([[ $item =~ ^[0-9a-f-]{36}$ ]] && echo 1 || echo "$item")"
check "bws oauth: connect says where the tokens are" "1" "$(grep -c "its tokens are in Bitwarden secret $item" /tmp/bws-connect)"
check "bws oauth: both tokens in that one secret, from one renewal" "ghu_mock_N ghr_mock_N" "$(bwsget "$item" | jq -r '"\(.credential) \(.refresh_token)"' | any_renewal)"
check "bws oauth: the secret is its credential" "gh-bws	bws:$item/credential" "$($vp secret list | grep '^gh-bws	')"
check "bws oauth: no OAuth token on the broker's disk" "0" "$(tokens_on_disk)"
check "bws oauth: listings never offer vp's own secret" "0" "$($vp store list bws 2>/dev/null | grep -c "$item")"
ph=$($vp grant gh-bws --machine local --host httpbin.org --path '/anything/bwsoauth/*' 2>/dev/null | cut -d= -f2)
check "bws oauth: the proxy reads the credential out of it" "1" \
  "$(grep -A2 -F "secret_id: \"$item\"" .state/iron-proxy.yaml | grep -c 'json_key: "credential"')"
check "bws oauth: device-flow token swapped for the placeholder" "Bearer ghu_mock_N" "$(call GET https://httpbin.org/anything/bwsoauth/u "$ph" | any_renewal)"
bws_renewed() { [[ $(bwsget "$item" | jq -r .credential) =~ ^ghu_mock_([2-9]|[1-9][0-9])$ ]]; }
wait_until "$life" bws_renewed
now_access=$(bwsget "$item" | jq -r .credential)
check "bws oauth: vp serve renewed the token in Bitwarden" "rotated" "$([[ $now_access =~ ^ghu_mock_([2-9]|[1-9][0-9])$ ]] && echo rotated || echo "$now_access")"
check "bws oauth: the proxy swaps the renewed token" "Bearer $(bwsget "$item" | jq -r .credential)" "$(call GET https://httpbin.org/anything/bwsoauth/u "$ph")"
check "bws oauth: the renewed refresh token was persisted (manual refresh works)" "refreshed" "$($vp connect refresh gh-bws 2>&1 | grep -o refreshed)"
check "bws oauth: agent env holds no OAuth token" "0" "$($vp run -- env | grep -cF -e ghu_mock_ -e ghr_mock_)"
if [[ ! $real_bws ]]; then
  $vp connect refresh gh-bws >/dev/null 2>&1
  n=$(vplines)
  echo 3 >.fake-bws/fail-writes
  $vp connect refresh gh-bws >/dev/null 2>&1
  logged 'gh-bws: saved the pending renewal to Bitwarden' "$n"
  check "bws oauth outage: vp serve writes them to Bitwarden once it answers" "saved, file gone" \
    "$(tail -n +$((n + 1)) .state/vp.log | grep 'gh-bws: saved the pending renewal' >/dev/null && echo saved), $([[ -e .state/oauth-pending/gh-bws ]] && echo 'file left' || echo 'file gone')"
  check "bws oauth outage: the saved refresh token is the live one" "refreshed" "$($vp connect refresh gh-bws 2>&1 | grep -o refreshed)"
fi
if [[ ! $real_bws ]]; then
  bws_other=77777777-1d2b-4c3d-8e4f-5a6b7c8d9e0f old=$item active_store=$(cat .state/store 2>/dev/null)
  $vp store use bws >/dev/null
  out=$(VP_BWS_TOKENS_PROJECT=$bws_other $vp connect move 2>&1)
  item=$(awk -F'\t' '$1 == "gh-bws" {print $5}' .state/oauth.tsv); item=${item#bws:}
  check "bws tokens project: vp connect move puts the tokens in it and deletes the old secret" "$bws_other 1" \
    "$(${VP_BWS} secret get "$item" | jq -r .projectId) $(${VP_BWS} secret get "$old" 2>&1 | grep -c 'Resource not found')"
  check "bws tokens project: the connection renews there" "refreshed" "$(VP_BWS_TOKENS_PROJECT=$bws_other $vp connect refresh gh-bws 2>&1 | grep -o refreshed)"
  check "bws tokens project: the proxy swaps the token read from it" "Bearer $(bwsget "$item" | jq -r .credential)" "$(call GET https://httpbin.org/anything/bwsoauth/u "$ph")"
  check "bws tokens project: run again, nothing moves" "1" "$(VP_BWS_TOKENS_PROJECT=$bws_other $vp connect move 2>&1 | grep -c 'already where new sign-ins go')"
  if [[ $active_store ]]; then echo "$active_store" >.state/store; else rm -f .state/store; fi
fi
check "bws oauth: still no OAuth token on the broker's disk" "0" "$(tokens_on_disk)"
$vp revoke "$ph" >/dev/null
$vp connect rm gh-bws >/dev/null
check "bws oauth: vp connect rm deletes the Bitwarden secret" "1" "$(${VP_BWS:-bws} secret get "$item" 2>&1 | grep -c 'Resource not found')"
if [[ ! $real_bws ]]; then
  VP_BWS_TOKENS_PROJECT=$bws_other VP_GITHUB_URL=http://127.0.0.1:18778 VP_GITHUB_API_URL=http://127.0.0.1:18778 \
    $vp connect github gh-bws2 --client-id Iv1.mock --store bws >/dev/null 2>&1
  item=$(awk -F'\t' '$1 == "gh-bws2" {print $5}' .state/oauth.tsv); item=${item#bws:}
  check "bws tokens project: a new sign-in saves its tokens there" "$bws_other" "$(${VP_BWS} secret get "$item" | jq -r .projectId)"
  $vp connect rm gh-bws2 >/dev/null
fi
kill $mock
[[ $real_bws ]] || unset BWS_ACCESS_TOKEN VP_BWS VP_BWS_PROJECT
