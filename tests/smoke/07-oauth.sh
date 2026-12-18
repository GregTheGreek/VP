if [[ ${VP_REAL_OP:-} == 1 ]]; then
  real_op=1 life=30
else
  real_op='' life=8
  export VP_OP=./fakes/fake-op VP_OP_VAULT=fixture-mock
  rm -f .fake-op/fail-writes
fi
python3 fakes/mock-github.py 18777 $life & mock=$!
wait_until 5 port_up 18777
VP_GITHUB_URL=http://127.0.0.1:18777 VP_GITHUB_API_URL=http://127.0.0.1:18777 $vp connect oauth2 gh-mock --preset github --client-id Iv1.mock >/dev/null 2>&1
store=$(store_of gh-mock)
oauth_health() { curl -s -H "Authorization: Bearer $(cat .state/ui-token)" http://127.0.0.1:9095/api/state | jq -c '.health.oauth[] | select(.name == "gh-mock")'; }
check "ui health: the connection, the account it signed in as, when its token expires" "gh-mock mock-octocat true" \
  "$(oauth_health | jq -r --argjson now "$(date +%s)" '"\(.name) \(.login) \(.expires > $now and .error == "")"')"
check "oauth: oauth.tsv names a 1Password item, not a token" "op://$VP_OP_VAULT/" "${store:0:$((6 + ${#VP_OP_VAULT}))}"
item_tokens() { echo "$(opread "$store/credential") $(opread "$store/refresh_token")"; }
check "oauth: both tokens are in the 1Password item, from one renewal" "ghu_mock_N ghr_mock_N" "$(one_renewal item_tokens)"
check "oauth: the secret is the item's credential, by op:// reference" "gh-mock	op:$store/credential" "$($vp secret list | grep '^gh-mock	')"
check "oauth: no OAuth token on the broker's disk" "0" "$(tokens_on_disk)"
check "oauth: vp op list and the catalog never offer the item's fields" "0" "$($vp op list 2>/dev/null | grep -cF "$store/")"
ph=$($vp grant gh-mock --machine local --host httpbin.org --path '/anything/ghoauth/*' 2>/dev/null | cut -d= -f2)
gh_url=https://httpbin.org/anything/ghoauth/user
check "oauth: the proxy reads it from 1Password" "1" "$(grep -cF "secret_ref: \"$store/credential\"" .state/iron-proxy.yaml)"
if [[ $real_op ]]; then
  check "oauth: device-flow token swapped for the placeholder" "Bearer ghu_mock_N" "$(call GET $gh_url "$ph" | any_renewal)"
else
  echo "SKIP  oauth: swaps from 1Password (iron-proxy can't read ./fakes/fake-op; run with VP_REAL_OP=1)"
fi
oauth_renewed() { [[ $(opread "$store/credential") =~ ^ghu_mock_([2-9]|[1-9][0-9])$ ]]; }
wait_until "$life" oauth_renewed
now_access=$(opread "$store/credential")
check "ui health: renewed, its expiry moved and no error" "true" \
  "$(oauth_health | jq -r --argjson now "$(date +%s)" '.expires > $now and .error == ""')"
check "oauth: vp serve renewed the token in 1Password" "rotated" "$([[ $now_access =~ ^ghu_mock_([2-9]|[1-9][0-9])$ ]] && echo rotated || echo "$now_access")"
if [[ $real_op ]]; then
  got=$(call GET $gh_url "$ph")
  check "oauth: the proxy swaps the renewed token (reload after the 1Password write)" "Bearer $(opread "$store/credential")" "$got"
fi
$vp connect refresh gh-mock >/dev/null 2>&1
check "oauth: rotated refresh token was persisted (manual refresh works)" "0" "$?"
check "oauth: agent env holds no OAuth token" "0" "$($vp run -- env | grep -cF -e "$(opread "$store/credential")" -e "$(opread "$store/refresh_token")")"
check "oauth: still no OAuth token on the broker's disk" "0" "$(tokens_on_disk)"
if [[ ! $real_op ]]; then
  $vp connect refresh gh-mock >/dev/null 2>&1
  n=$(vplines)
  echo 3 >.fake-op/fail-writes
  out=$($vp connect refresh gh-mock 2>&1)
  check "oauth outage: the renewal says where its tokens wait" "1" "$(grep -c 'wait in .state/oauth-pending/gh-mock until it takes them' <<<"$out")"
  logged 'gh-mock: saved the pending renewal to 1Password' "$n"
  check "oauth outage: vp serve writes them to 1Password once it answers" "saved, file gone" \
    "$(tail -n +$((n + 1)) .state/vp.log | grep 'saved the pending renewal' >/dev/null && echo saved), $([[ -e .state/oauth-pending/gh-mock ]] && echo 'file left' || echo 'file gone')"
  check "oauth outage: the saved refresh token is the live one" "refreshed" "$($vp connect refresh gh-mock 2>&1 | grep -o refreshed)"
  n=$(vplines)
  mkdir -p .state/oauth-pending && printf 'ghu_mock_stale\tghr_mock_stale\tghr_mock_older\n' >.state/oauth-pending/gh-mock
  logged 'gh-mock: dropped a pending renewal' "$n"
  check "oauth outage: a stale pending renewal (its predecessor no longer in 1Password) is dropped, the live tokens never overwritten" "dropped live" \
    "$(tail -n +$((n + 1)) .state/vp.log | grep 'dropped a pending renewal' >/dev/null && echo dropped) $([[ $(opread "$store/credential") == ghu_mock_stale ]] && echo overwritten || echo live)"
  check "oauth outage: still renews after the stale one" "refreshed" "$($vp connect refresh gh-mock 2>&1 | grep -o refreshed)"
fi

bk=$(mktemp -d)
refresh_in() { VP_STATE=$1 VP_NO_RELOAD=1 $vp connect refresh gh-mock 2>&1 | grep -o -e refreshed -e bad_refresh_token; }
if [[ -f $bk_key ]]; then
  $vp backup "$bk/old.vpbak" 2>/dev/null
  $vp connect refresh gh-mock >/dev/null 2>&1
  notes=$(restore_to "$bk/old" "$bk/old.vpbak")
  check "backup: restore says the tokens are in 1Password" "1" "$(grep -c "^connection gh-mock: its tokens are in 1Password item ${store#op://}" <<<"$notes")"
  check "backup: no OAuth token in the restored state" "0" "$(tokens_on_disk "$bk/old")"
  check "backup: a backup older than the last renewal still renews" "refreshed" "$(refresh_in "$bk/old")"
  check "backup: and the live broker renews after it" "refreshed" \
    "$(VP_NO_RELOAD=1 $vp connect refresh gh-mock 2>&1 | grep -o -e refreshed -e bad_refresh_token)"
fi
revoke_smoke_local
ph=$($vp grant gh-mock --machine local --provider github --var SMOKE_GH_OAUTH 2>/dev/null | cut -d= -f2)
if [[ $real_op ]]; then
  prun curl -s -o /dev/null -H "Authorization: Bearer $ph" https://api.github.com/user
  prun curl -s -o /dev/null -X POST -H "Authorization: Bearer $ph" https://api.github.com/gists
  check "oauth + preset github: token swapped for GET /user, not for POST /gists" \
    "swapped rejected:outside_rules" "$(events "$ph")"
fi
$vp revoke "$ph" >/dev/null
$vp connect rm gh-mock >/dev/null
check "oauth: vp connect rm deletes the 1Password item" "1" "$(opread "$store/credential" | grep -c ERROR)"
VP_GITHUB_URL=http://127.0.0.1:18777 VP_GITHUB_API_URL=http://127.0.0.1:18777 $vp connect github gh-rmgrant --client-id Iv1.mock >/dev/null 2>&1
$vp grant gh-rmgrant --machine local --host httpbin.org --path '/anything/rmgrant/*' 2>/dev/null >/dev/null
grant_states() { $vp list --json | jq -r '[.grants[] | select(.secret == "gh-rmgrant") | .status] | join(",")'; }
check "oauth: a grant on the connection is active before connect rm" "active" "$(grant_states)"
$vp connect rm gh-rmgrant >/dev/null
check "oauth: vp connect rm revokes the connection's grants, as secret rm does" "revoked" "$(grant_states)"
VP_GITHUB_URL=http://127.0.0.1:18777 VP_GITHUB_API_URL=http://127.0.0.1:18777 $vp connect github gh-rmgrant --client-id Iv1.mock >/dev/null 2>&1
check "oauth: reconnecting under the removed connection's name does not revive its grant" "revoked" "$(grant_states)"
rm_store=$(store_of gh-rmgrant)
VP_MGMT=127.0.0.1:9 $vp connect rm gh-rmgrant >/dev/null 2>&1
check "oauth: vp connect rm still deletes the 1Password item and the connection when the proxy reload fails" "1 0" \
  "$(opread "$rm_store/credential" 2>/dev/null | grep -c ERROR) $($vp secret list | grep -c '^gh-rmgrant')"

mv .state/github-app.tsv .state/github-app.tsv.smoke 2>/dev/null
VP_GITHUB_URL=http://127.0.0.1:18777 VP_GITHUB_API_URL=http://127.0.0.1:18777 \
  $vp connect github --create-app --public-url http://127.0.0.1:18788 --listen 127.0.0.1:18788 --name smoke-app >/tmp/vp-create-app.log 2>&1 &
creator=$!
wait_until 5 grep -q 'http://127.0.0.1:18788/' /tmp/vp-create-app.log
start=$(grep -o 'http://127.0.0.1:18788/[^ ]*' /tmp/vp-create-app.log | head -1)
check "create-app: the start page, which holds the state, needs the link vp printed" "404 404 200" \
  "$(for u in http://127.0.0.1:18788/ 'http://127.0.0.1:18788/?state=nope' "$start"; do curl -s -o /dev/null -w '%{http_code} ' "$u"; done | xargs)"
form=$(curl -s "$start")
action=$(sed -n 's/.*action="\([^"]*\)".*/\1/p' <<<"$form" | sed 's/&amp;/\&/g')
manifest=$(sed -n 's/.*name="manifest" value="\([^"]*\)".*/\1/p' <<<"$form" | sed 's/&quot;/"/g; s/&lt;/</g; s/&gt;/>/g; s/&amp;/\&/g')
curl -s -o /dev/null -L --data-urlencode "manifest=$manifest" "$action"
wait $creator
check "create-app: manifest asks for the right app" "smoke-app true http://127.0.0.1:18788/done write" \
  "$(curl -s http://127.0.0.1:18777/last-manifest | jq -r '[.name, .public, .redirect_url, .default_permissions.contents] | join(" ")')"
check "create-app: client ID saved, app secrets discarded" "Iv23.mockclient 0" \
  "$(cut -f2 .state/github-app.tsv) $(grep -rlIF --exclude-dir=bin -e MOCK-SECRET -e 'RSA PRIVATE' .state | wc -l)"
check "create-app: forged state is refused" "400" \
  "$($vp connect github --create-app --public-url http://127.0.0.1:18789 --listen 127.0.0.1:18789 >/dev/null 2>&1 & forged=$!; wait_until 5 port_up 18789; curl -s -o /dev/null -w '%{http_code}' 'http://127.0.0.1:18789/done?code=mc9&state=nope'; kill $forged 2>/dev/null)"
VP_GITHUB_URL=http://127.0.0.1:18777 $vp connect github gh-app >/dev/null 2>&1
check "create-app: sign-in works without --client-id" "Iv23.mockclient" "$(grep -P '^gh-app\t' .state/oauth.tsv | cut -f4)"
$vp connect rm gh-app >/dev/null
rm -f .state/github-app.tsv; mv .state/github-app.tsv.smoke .state/github-app.tsv 2>/dev/null

tok=$(curl -s -d 'client_id=Iv1.mock&device_code=dev_mock&grant_type=urn:ietf:params:oauth:grant-type:device_code' \
  http://127.0.0.1:18777/login/oauth/access_token)
old_access=$(sed 's/.*access_token=\([^&]*\).*/\1/' <<<"$tok") old_refresh=$(sed 's/.*refresh_token=\([^&]*\).*/\1/' <<<"$tok")
(umask 077; printf '%s' "$old_access" >.state/vault/gh-legacy)
n=$(vplines)
printf 'gh-legacy\tfile:.state/vault/gh-legacy\n' >>.state/secrets.tsv
printf 'gh-legacy\tgithub\thttp://127.0.0.1:18777\tIv1.mock\t%s\t%s\t%s\t0\n' "$old_refresh" "$(($(date +%s) + 3600))" $life >>.state/oauth.tsv
logged "moved connection gh-legacy's tokens into 1Password" "$n"
store=$(store_of gh-legacy)
check "migration: oauth.tsv now names a 1Password item" "op://$VP_OP_VAULT/" "${store:0:$((6 + ${#VP_OP_VAULT}))}"
check "migration: the item holds both tokens" "$old_access $old_refresh" "$(opread "$store/credential") $(opread "$store/refresh_token")"
check "migration: the secret points at the item, the vault file is gone" "gh-legacy	op:$store/credential gone" \
  "$($vp secret list | grep '^gh-legacy	') $([[ -e .state/vault/gh-legacy ]] && echo left || echo gone)"
check "migration: it renews from 1Password" "refreshed" "$($vp connect refresh gh-legacy 2>&1 | grep -o refreshed)"
check "migration: no OAuth token on the broker's disk" "0" "$(tokens_on_disk)"
$vp connect rm gh-legacy >/dev/null
kill $mock
[[ $real_op ]] || unset VP_OP VP_OP_VAULT
rm -rf "$bk"
