if [[ ${VP_REAL_OP:-} == 1 ]]; then
  real_op=1
else
  real_op=''
  export VP_OP=./fakes/fake-op VP_OP_VAULT=fixture-mock
  rm -f .fake-op/fail-writes
fi
oa_life=8
oa=http://127.0.0.1:18795
oa_secret=MOCK-oauth-secret
python3 fakes/mock-oauth.py 18795 $oa_life & oa_mock=$!
sleep 0.5
oa_tmp=$(mktemp -d)

oa_begin() {
  oa_name=$1; shift
  mkfifo "$oa_tmp/$oa_name.in"
  timeout 60 $vp connect oauth2 "$oa_name" --auth-url $oa/authorize --token-url $oa/token "$@" \
    <"$oa_tmp/$oa_name.in" >"$oa_tmp/$oa_name.out" 2>"$oa_tmp/$oa_name.err" &
  oa_pid=$!
  exec 7>"$oa_tmp/$oa_name.in"
}
oa_send() { printf '%s\n' "$1" >&7; }
oa_open() {
  local u=''
  for _ in $(seq 50); do
    u=$(grep -oE 'https?://[^ ]*code_challenge=[^ ]*' "$oa_tmp/$oa_name.err" | head -1)
    [[ -n $u ]] && break
    sleep 0.2
  done
  echo "$u"
}
oa_redirect() { curl -s -o /dev/null -w '%{redirect_url}' "$(oa_open)"; }
oa_forged() { sed 's/state=[^&]*/state=forged/' <<<"$1"; }
oa_stateless() { sed -E 's/[?&]state=[^&]*//' <<<"$1"; }
oa_waiting() { sleep 0.5; kill -0 $oa_pid 2>/dev/null && echo waiting || echo exited; }
oa_hint() { grep -c "must have this redirect URI registered, exactly: $1\$" "$oa_tmp/$oa_name.err"; }
oa_end() {
  wait $oa_pid; oa_code=$?; exec 7>&-
  ((oa_code == 0)) || sed "s/^/      vp connect oauth2 $oa_name: /" "$oa_tmp/$oa_name.err" | grep -v code_challenge= | tail -4
}
oa_last() { curl -s $oa/last; }
oa_health() { uapi $ui/api/state | jq -c --arg n "$1" '.health.oauth[] | select(.name == $n)'; }
oa_refresh() { $vp connect refresh "$1" 2>&1; }

curl -s -o /dev/null -w '%{http_code}' -X POST -H 'Content-Type: application/json' -d '{"url":"http://127.0.0.1:8790/callback?code=x&state=y"}' $ui/api/oauth/paste >"$oa_tmp/nopaste"
check "oauth2 owner paste: refused without the owner token, 404 while no flow waits" "401 404" \
  "$(cat "$oa_tmp/nopaste") $(uapi -o /dev/null -w '%{http_code}' -H 'Content-Type: application/json' -d '{"url":"http://127.0.0.1:8790/callback?code=x&state=y"}' $ui/api/oauth/paste)"

oa_begin oa-loop --client-id pub-smoke --scope read --scope write
open=$(oa_open)
check "oauth2 loopback: the authorization URL asks for S256 PKCE, a state, both scopes and the default redirect" \
  "code S256 1 1 read write http://127.0.0.1:8790/callback" \
  "$(python3 -c 'import sys, urllib.parse as u; q = dict(u.parse_qsl(u.urlsplit(sys.argv[1]).query)); print(q.get("response_type"), q.get("code_challenge_method"), int(len(q.get("code_challenge", "")) >= 43), int(len(q.get("state", "")) >= 16), q.get("scope"), q.get("redirect_uri"))' "$open")"
cb=$(curl -s -o /dev/null -w '%{redirect_url}' "$open")
check "oauth2 loopback: vp names the redirect URI to register" "1" "$(oa_hint http://127.0.0.1:8790/callback)"
check "oauth2 loopback: the listener refuses a wrong or missing state and keeps waiting" "400 400 waiting" \
  "$(curl -s -o /dev/null -w '%{http_code}' "$(oa_forged "$cb")") $(curl -s -o /dev/null -w '%{http_code}' "$(oa_stateless "$cb")") $(oa_waiting)"
curl -s -o /dev/null "$cb"
oa_end
check "oauth2 loopback: the flow completes through the listener" "0" "$oa_code"
check "oauth2 no secret: client_id and the verifier in the body, no secret anywhere" "pub-smoke true false false" \
  "$(oa_last | jq -r '[.form.client_id, (.form.code_verifier | length >= 43), (.form | has("client_secret")), (.headers | has("Authorization"))] | join(" ")')"
verifier=$(oa_last | jq -r '.form.code_verifier // empty')
verifier=${verifier:-no-verifier-was-sent}
store=$(store_of oa-loop)
check "oauth2: the item holds the access and refresh tokens, no client secret" "oa_mock_ or_mock_ none" \
  "$(opread "$store/credential" | grep -o '^oa_mock_') $(opread "$store/refresh_token" | grep -o '^or_mock_') $(opread "$store/client_secret" | grep -q '^MOCK-' && echo stored || echo none)"
check "oauth2: the secret is the item's credential" "oa-loop	op:$store/credential" "$($vp secret list | grep '^oa-loop	')"

before=$(date +%s)
r1=$(opread "$store/refresh_token")
out=$(oa_refresh oa-loop)
r2=$(opread "$store/refresh_token")
check "oauth2 rotation: a refresh stores a new refresh token and the old one is dead at the provider" "refreshed new invalid_grant" \
  "$(grep -o refreshed <<<"$out") $([[ $r2 == or_mock_* && $r2 != "$r1" ]] && echo new || echo "$r2") $(curl -s -d "grant_type=refresh_token&refresh_token=$r1&client_id=pub-smoke" $oa/token | jq -r .error)"
check "oauth2 rotation: the stored one works for the next refresh" "refreshed" "$(oa_refresh oa-loop | grep -o refreshed)"
check "oauth2 health: renewed, expiry ahead, no error or code, since is the last rotation" "true" \
  "$(oa_health oa-loop | jq -r --argjson now "$(date +%s)" --argjson b "$before" '.expires > $now and .error == "" and .code == "" and .since >= $b and .since <= $now')"
printf 'MOCK-not-the-token' >.state/vault/oa-loop-other
{
  $vp secret add oa-loop fixture:vault/oa-loop-other
  $vp secret rm oa-loop
} >/dev/null 2>"$oa_tmp/own-row.err"
check "oauth2 credential row: vp secret add and rm on a connection's name are refused, pointing to vp connect rm, and its row and renewal are untouched" \
  "2 oa-loop	op:$store/credential no-vault-file refreshed" \
  "$(grep -c 'remove the connection with `vp connect rm oa-loop`' "$oa_tmp/own-row.err") $($vp secret list | grep '^oa-loop	') $([[ -e .state/vault/oa-loop ]] && echo vault-file || echo no-vault-file) $(oa_refresh oa-loop | grep -o refreshed)"
rm -f .state/vault/oa-loop-other

oa_begin oa-paste --client-id basic-smoke --client-secret-stdin --client-auth basic
oa_send "$oa_secret"
cb=$(oa_redirect)
oa_send "$(oa_forged "$cb")"
oa_send "$(oa_stateless "$cb")"
check "oauth2 paste: a pasted URL with a wrong or missing state is refused on stderr and vp keeps waiting" "waiting said" \
  "$(oa_waiting) $(grep -qi state <(grep -v '^Open ' "$oa_tmp/oa-paste.err") && echo said || echo silent)"
oa_send "$cb"
oa_end
check "oauth2 paste: the flow completes from the redirect URL pasted on stdin" "0" "$oa_code"
check "oauth2 basic: the secret goes as Basic, neither client_id nor client_secret in the body" "basic-smoke:$oa_secret false false" \
  "$(oa_last | jq -r '(.headers.Authorization | sub("^Basic "; "") | @base64d), (.form | has("client_id")), (.form | has("client_secret"))' | paste -sd' ')"
store=$(store_of oa-paste)
check "oauth2 basic: the client secret is in the connection's item" "$oa_secret" "$(opread "$store/client_secret")"
check "oauth2 basic: refresh sends the secret from the item" "refreshed Basic" \
  "$(oa_refresh oa-paste | grep -o refreshed) $(oa_last | jq -r '.headers.Authorization | split(" ")[0]')"

oa_begin oa-broker --client-id post-broker-form --client-secret-stdin --callback broker
oa_send "$oa_secret"
cb=$(oa_redirect)
check "oauth2 broker: the redirect is the owner page's callback route, and vp names it" "$ui/oauth/oa-broker/callback 1" \
  "${cb%%\?*} $(oa_hint "$ui/oauth/oa-broker/callback")"
check "oauth2 broker: the callback refuses a wrong or missing state without the owner token, and vp keeps waiting" "400 400 waiting" \
  "$(curl -s -o /dev/null -w '%{http_code}' "$(oa_forged "$cb")") $(curl -s -o /dev/null -w '%{http_code}' "$(oa_stateless "$cb")") $(oa_waiting)"
check "oauth2 broker: the callback answers without the owner token" "200" "$(curl -s -o /dev/null -w '%{http_code}' "$cb")"
oa_end
check "oauth2 broker: the flow completes through vp serve" "0" "$oa_code"
check "oauth2 post: client_id and client_secret in the body, no Basic, redirect_uri is the callback route" \
  "post-broker-form $oa_secret false $ui/oauth/oa-broker/callback" \
  "$(oa_last | jq -r '[.form.client_id, .form.client_secret, (.headers | has("Authorization")), .form.redirect_uri] | join(" ")')"
store=$(store_of oa-broker)
check "oauth2 form replies: tokens read from a form-encoded reply" "oa_mock_ or_mock_ refreshed" \
  "$(opread "$store/credential" | grep -o '^oa_mock_') $(opread "$store/refresh_token" | grep -o '^or_mock_') $(oa_refresh oa-broker | grep -o refreshed)"

oa_begin oa-owner --client-id pub-owner-slack
cb=$(oa_redirect)
owner_paste() { uapi -o /dev/null -w '%{http_code}' -H 'Content-Type: application/json' -d "$(jq -cn --arg u "$1" '{url: $u}')" $ui/api/oauth/paste; }
check "oauth2 owner paste: the owner page lists the waiting flow" "true" "$(uapi $ui/api/state | jq '.health.oauth_waiting | index("oa-owner") != null')"
check "oauth2 owner paste: a URL with a wrong or missing state is refused and vp keeps waiting" "400 400 waiting" \
  "$(owner_paste "$(oa_forged "$cb")") $(owner_paste "$(oa_stateless "$cb")") $(oa_waiting)"
check "oauth2 owner paste: the owner page takes the redirect URL" "200" "$(owner_paste "$cb")"
oa_end
check "oauth2 owner paste: the flow completes and stops waiting" "0 false" \
  "$oa_code $(uapi $ui/api/state | jq '.health.oauth_waiting | index("oa-owner") != null')"
store=$(store_of oa-owner)
check "oauth2 slack: tokens read from under authed_user" "oa_mock_ or_mock_" \
  "$(opread "$store/credential" | grep -o '^oa_mock_') $(opread "$store/refresh_token" | grep -o '^or_mock_')"

oa_begin oa-google --client-id post-google-norotate --client-secret-stdin
oa_send "$oa_secret"
curl -s -o /dev/null "$(oa_redirect)"
oa_end
check "oauth2 google-shaped: the flow completes" "0" "$oa_code"
store=$(store_of oa-google)

oa_begin oa-dot --client-id pub-dot --callback broker
dot_pid=$oa_pid; dot_cb=$(oa_redirect)
oa_begin oa-dot.v2 --client-id pub-dot --callback broker
dotv2_pid=$oa_pid; dotv2_cb=$(oa_redirect)
check "oauth2 dotted names: the owner page lists both waiting flows" "true true" \
  "$(uapi $ui/api/state | jq -r '.health.oauth_waiting | "\(index("oa-dot") != null) \(index("oa-dot.v2") != null)"')"
check "oauth2 dotted names: each callback reaches its own flow" "200 200" \
  "$(curl -s -o /dev/null -w '%{http_code}' "$dot_cb") $(curl -s -o /dev/null -w '%{http_code}' "$dotv2_cb")"
wait $dot_pid; dot_code=$?; wait $dotv2_pid; dotv2_code=$?; exec 7>&-
check "oauth2 dotted names: both flows complete and leave no claim behind" "0 0 0" \
  "$dot_code $dotv2_code $(ls .state/oauth-flows 2>/dev/null | grep -c '^oa-dot')"
$vp connect rm oa-dot >/dev/null; $vp connect rm oa-dot.v2 >/dev/null
pg_start() { uapi -X POST --data-urlencode "origin=$ui" "$@" $ui/api/oauth/start; }
pg_q() { python3 -c 'import sys, urllib.parse as u; q = dict(u.parse_qsl(u.urlsplit(sys.argv[1]).query)); print(*[q.get(k) for k in sys.argv[2:]])' "$@"; }
pg_waiting() { uapi $ui/api/state | jq --arg n "$1" '.health.oauth_waiting | index($n) != null'; }
pg_app() { awk -F'\t' -v n="$1" '$1 == n' .state/oauth-apps.tsv 2>/dev/null | cut -f2- | tr '\t' '|'; }
r=$(pg_start -d name=oa-page --data-urlencode "issuer=$oa" -d client_id=post-page --data-urlencode "client_secret=$oa_secret" --data-urlencode 'scope=read write')
open=$(jq -r .url <<<"$r")
check "oauth2 page: the owner page starts a sign-in with S256 PKCE, its scopes and the broker callback, and lists it as waiting" \
  "code S256 post-page read write $ui/oauth/oa-page/callback false true" \
  "$(pg_q "$open" response_type code_challenge_method client_id scope redirect_uri) $(jq -r .loopback <<<"$r") $(pg_waiting oa-page)"
cb=$(curl -s -o /dev/null -w '%{redirect_url}' "$open")
check "oauth2 page: the callback refuses a wrong or missing state, and the sign-in keeps waiting" "400 400 true" \
  "$(curl -s -o /dev/null -w '%{http_code}' "$(oa_forged "$cb")") $(curl -s -o /dev/null -w '%{http_code}' "$(oa_stateless "$cb")") $(pg_waiting oa-page)"
check "oauth2 page: vp serve finishes the sign-in itself, without the owner token, and sends the browser to the grant sheet" \
  "303 /grant?connected=oa-page" "$(curl -s -o /dev/null -D - "$cb" | tr -d '\r' | awk 'NR == 1 {c = $2} tolower($1) == "location:" {l = $2} END {print c, l}')"
pg_store=$(store_of oa-page)
check "oauth2 page: the item holds the tokens and the client secret, and the sign-in no longer waits" "oa_mock_ or_mock_ $oa_secret false" \
  "$(opread "$pg_store/credential" | grep -o '^oa_mock_') $(opread "$pg_store/refresh_token" | grep -o '^or_mock_') $(opread "$pg_store/client_secret") $(pg_waiting oa-page)"
check "oauth2 page: the connection keeps its sign-in settings, and connections from the page and the terminal both offer Reconnect" \
  "$oa/authorize|read write|$ui/oauth/oa-page/callback| true true" \
  "$(pg_app oa-page) $(oa_health oa-page | jq -r .reconnect) $(oa_health oa-loop | jq -r .reconnect)"
$vp grant oa-page --machine local --host httpbin.org --path '/anything/oa-page/*' >/dev/null 2>&1
r=$(pg_start -d name=oa-page -d reconnect=1)
open=$(jq -r .url <<<"$r")
check "oauth2 page reconnect: one click starts the same sign-in from the saved client ID, scopes and broker callback" \
  "post-page read write $ui/oauth/oa-page/callback false" "$(pg_q "$open" client_id scope redirect_uri) $(jq -r .loopback <<<"$r")"
cb=$(curl -s -o /dev/null -w '%{redirect_url}' "$open")
twice=(); for i in 1 2; do curl -s -o /dev/null -w '%{http_code}\n' "$cb" >"$oa_tmp/twice.$i" & twice+=($!); done; wait "${twice[@]}"
check "oauth2 page reconnect: the same callback twice at once finishes one sign-in and refuses the other, without a hand-off" "303 refused 0" \
  "$(sort "$oa_tmp"/twice.* | sed 's/^40[049]$/refused/' | xargs) $(ls -a .state/oauth-flows 2>/dev/null | grep -c '\.query$')"
pg_new=$(store_of oa-page)
check "oauth2 page reconnect: a new item with the client secret replaces the old one, which is deleted; the secret keeps its name and renews" \
  "new gone $oa_secret oa-page	op:$pg_new/credential refreshed" \
  "$([[ $pg_new != "$pg_store" ]] && echo new || echo same) $(opread "$pg_store/credential" >/dev/null 2>&1 && echo kept || echo gone) $(opread "$pg_new/client_secret") $($vp secret list | grep '^oa-page	') $(oa_refresh oa-page | grep -o refreshed)"
check "oauth2 page reconnect: the grant made before it stays active and now reads the new item" "active 1 0" \
  "$(uapi $ui/api/state | jq -r '[.grants[] | select(.secret == "oa-page")] | if length == 1 then .[0].state else length end') $(grep -cF "secret_ref: \"$pg_new/credential\"" .state/iron-proxy.yaml) $(grep -cF "secret_ref: \"$pg_store/credential\"" .state/iron-proxy.yaml)"
revoke_smoke_local
r=$(pg_start -d name=oa-page2 --data-urlencode "issuer=$oa" -d client_id=pub-page2)
cb=$(curl -s -o /dev/null -w '%{redirect_url}' "$(jq -r .url <<<"$r")")
check "oauth2 page paste: the owner page finishes its own sign-in from a pasted address and names the connection" "oa-page2 oa_mock_" \
  "$(uapi -H 'Content-Type: application/json' -d "$(jq -cn --arg u "$cb" '{url: $u}')" $ui/api/oauth/paste | jq -r .connected) $(opread "$(store_of oa-page2)/credential" | grep -o '^oa_mock_')"
r=$(pg_start -d name=oa-deny --data-urlencode "issuer=$oa" -d client_id=pub-deny)
cb=$(curl -s -o /dev/null -w '%{redirect_url}' "$(jq -r .url <<<"$r")&deny=1")
check "oauth2 page: a sign-in the provider refuses says why, saves nothing and stops waiting" "400 1 0 false" \
  "$(curl -s -o "$oa_tmp/deny.html" -w '%{http_code}' "$cb") $(grep -c access_denied "$oa_tmp/deny.html") $(store_of oa-deny | wc -l) $(pg_waiting oa-deny)"
r=$(pg_start -d name=oa-pslack -d preset=slack -d client_id=pub-pslack)
check "oauth2 page slack: a loopback-only preset gets the localhost redirect, to paste, and without scopes asks for the manifest's user scopes, comma-joined" \
  "true http://localhost:8790/callback $($vp connect oauth2 --preset slack --manifest | jq -r '.oauth_config.scopes.user | join(",")') slack.com" \
  "$(jq -r '"\(.loopback) \(.redirect)"' <<<"$r") $(pg_q "$(jq -r .url <<<"$r")" user_scope) $(jq -r .url <<<"$r" | cut -d/ -f3)"
oa_begin oa-clin --preset linear --auth-url $oa/authorize --token-url $oa/token --client-id pub-clin --redirect-uri http://127.0.0.1:18798/callback
check "oauth2 presets: without scopes, Linear asks for read and write and Google for read-only Drive, on the page and in vp connect" \
  "read,write https://www.googleapis.com/auth/drive.readonly read,write" \
  "$(pg_q "$(pg_start -d name=oa-plin -d preset=linear -d client_id=pub-plin | jq -r .url)" scope) $(pg_q "$(pg_start -d name=oa-pgoo -d preset=google -d client_id=pub-pgoo | jq -r .url)" scope) $(pg_q "$(oa_open)" scope)"
kill -INT $oa_pid 2>/dev/null; wait $oa_pid 2>/dev/null; exec 7>&-
printf 'MOCK-plain' >.state/vault/oa-plain
$vp secret add oa-plain fixture:vault/oa-plain >/dev/null
oa_begin oa-term --client-id pub-term
oa_open >/dev/null
check "oauth2 page refusals: no owner token, an ordinary secret's name, a name a terminal sign-in holds, and reconnecting a name that is no connection" "401 400 409 400" \
  "$(curl -s -o /dev/null -w '%{http_code}' -X POST -d name=oa-x --data-urlencode "issuer=$oa" $ui/api/oauth/start) $(pg_start -o /dev/null -w '%{http_code}' -d name=oa-plain --data-urlencode "issuer=$oa" -d client_id=pub-x) $(pg_start -o /dev/null -w '%{http_code}' -d name=oa-term --data-urlencode "issuer=$oa" -d client_id=pub-x) $(pg_start -o /dev/null -w '%{http_code}' -d name=oa-plain -d reconnect=1)"
kill -INT $oa_pid 2>/dev/null; wait $oa_pid 2>/dev/null; exec 7>&-
$vp secret rm oa-plain >/dev/null; rm -f .state/vault/oa-plain
$vp connect rm oa-page >/dev/null; $vp connect rm oa-page2 >/dev/null
check "oauth2 page: vp connect rm drops the connection's sign-in settings" "" "$(pg_app oa-page)$(pg_app oa-page2)"

oa_begin oa-race --client-id pub-race
race_cb=$(oa_redirect)
items_before=$(ls .fake-op/items | wc -l)
printf 'race-owner-secret' >.state/vault/oa-race-own
$vp secret add oa-race fixture:vault/oa-race-own >/dev/null
curl -s -o /dev/null "$race_cb"
oa_end
check "oauth2 secret created during the wait: the sign-in is refused, the owner's secret and item count are untouched" "refused fixture:vault/oa-race-own 0 $items_before" \
  "$( ((oa_code)) && echo refused || echo installed) $($vp secret list | awk -F'\t' '$1 == "oa-race" {print $2}') $(store_of oa-race | wc -l) $(ls .fake-op/items | wc -l)"
$vp secret rm oa-race >/dev/null; rm -f .state/vault/oa-race-own

oa_begin oa-reconn --client-id pub-reconn
curl -s -o /dev/null "$(oa_redirect)"
oa_end
reconn_old=$(store_of oa-reconn)
VP_MGMT=127.0.0.1:1 oa_begin oa-reconn --client-id pub-reconn
curl -s -o /dev/null "$(oa_redirect)"
oa_end
check "oauth2 reconnect while the proxy is unreachable: the connection is saved and the previous item is deleted, not orphaned" "failed $(store_of oa-reconn | wc -l) gone" \
  "$( ((oa_code)) && echo failed || echo ok) $(store_of oa-reconn | wc -l) $([[ $(store_of oa-reconn) != "$reconn_old" ]] && ! opread "$reconn_old/credential" >/dev/null 2>&1 && echo gone || echo orphaned)"
$vp connect rm oa-reconn >/dev/null
g_refresh=$(opread "$store/refresh_token") g_access=$(opread "$store/credential")
g_since=$(oa_health oa-google | jq -r .since)
check "oauth2 google-shaped: refreshes twice without a refresh_token in the reply" "refreshed refreshed" \
  "$(oa_refresh oa-google | grep -o refreshed) $(oa_refresh oa-google | grep -o refreshed)"
check "oauth2 google-shaped: keeps its refresh token, the access token changed" "kept changed" \
  "$([[ $(opread "$store/refresh_token") == "$g_refresh" ]] && echo kept || echo lost) $([[ $(opread "$store/credential") != "$g_access" ]] && echo changed || echo same)"
check "oauth2 google-shaped: still expires (not marked never-expiring), no error, since unchanged" "true" \
  "$(oa_health oa-google | jq -r --argjson now "$(date +%s)" --argjson s "$g_since" '.expires > $now and .error == "" and .since == $s')"

oa_fail() { curl -s -o /dev/null -d "client_id=$1&mode=$2" $oa/fail; }
declare -A oa_access
oa_fail basic-smoke invalid_client; oa_fail post-broker-form 503; oa_fail pub-owner-slack 429; oa_fail post-google-norotate forbidden
sleep 1
for c in oa-paste oa-broker oa-owner oa-google; do oa_access[$c]=$(opread "$(store_of $c)/credential"); done
split='.health.oauth | map(select(.name | startswith("oa-")) | {(.name): "\(.code)|\(.dead)|\(.error != "")"}) | add'
want='invalid_client|false|true |false|true |false|true invalid_grant|true|true'
for _ in $(seq 90); do
  h=$(uapi $ui/api/state | jq -c "$split")
  got=$(jq -r '[.["oa-paste"], .["oa-broker"], .["oa-owner"], .["oa-google"]] | join(" ")' <<<"$h")
  [[ $got == "$want" ]] && break
  sleep 1
done
check "oauth2 refusal split: health code|dead|error for 401 invalid_client, 503, 429 and 403 invalid_grant" "$want" "$got"
h=$(uapi $ui/api/state)
check "oauth2 refusal split: health says why in words" "client temporary temporary sign in again" \
  "$(jq -r '.health.oauth[] | select(.name == "oa-paste") | .error' <<<"$h" | grep -oi 'client' | head -1) $(for c in oa-broker oa-owner; do jq -r --arg c $c '.health.oauth[] | select(.name == $c) | .error' <<<"$h" | grep -o temporary | head -1; done | paste -sd' ') $(jq -r '.health.oauth[] | select(.name == "oa-google") | .error' <<<"$h" | grep -o 'sign in again' | head -1)"
check "oauth2 refusal split: vp connect refresh names the client for invalid_client, says temporary for 503, sign in again for a 403 invalid_grant" \
  "invalid_client client temporary invalid_grant sign in again" \
  "$(out=$(oa_refresh oa-paste); echo "$(grep -o invalid_client <<<"$out" | head -1) $(grep -oE 'client (ID|secret)' <<<"$out" | head -1 | cut -d' ' -f1)") $(oa_refresh oa-broker | grep -o temporary | head -1) $(out=$(oa_refresh oa-google); echo "$(grep -o invalid_grant <<<"$out" | head -1) $(grep -o 'sign in again' <<<"$out" | head -1)")"
check "oauth2 refusal split: every refused connection keeps its access token for the proxy" "same same same same" \
  "$(for c in oa-paste oa-broker oa-owner oa-google; do [[ $(opread "$(store_of $c)/credential") == "${oa_access[$c]}" ]] && echo same || echo changed; done | paste -sd' ')"
for c in basic-smoke post-broker-form pub-owner-slack post-google-norotate; do oa_fail $c ''; done
check "oauth2 refusal split: they renew once the provider answers again" "refreshed refreshed refreshed" \
  "$(for c in oa-paste oa-broker oa-google; do oa_refresh $c | grep -o refreshed | head -1; done | paste -sd' ')"

secrets=$($vp secret list)
check "oauth2 grants: each connection is one secret pointing at its credential, never the refresh token or client secret" "3 0" \
  "$(grep -cE '^oa-(loop|paste|broker)	op:.*/credential$' <<<"$secrets") $(grep -cE '/(refresh_token|client_secret)' <<<"$secrets")"
store=$(store_of oa-paste)
check "oauth2 grants: the client secret and refresh token can't be added as secrets" "refused refused" \
  "$(for f in client_secret refresh_token; do $vp secret add oa-steal-$f "op:$store/$f" >/dev/null 2>&1 && echo added || echo refused; done | paste -sd' ')"
$vp secret rm oa-steal-client_secret >/dev/null 2>&1; $vp secret rm oa-steal-refresh_token >/dev/null 2>&1
ph=$($vp grant oa-paste --machine local --host httpbin.org --path '/anything/oauth2/*' 2>/dev/null | cut -d= -f2)
check "oauth2 grants: the connection is grantable, by its credential" "1 1" \
  "$([[ $ph == ph_* ]] && echo 1 || echo 0) $(grep -cF "secret_ref: \"$store/credential\"" .state/iron-proxy.yaml)"
$vp revoke "$ph" >/dev/null 2>&1
oa_leak=$({
  cat .state/vp.log .state/audit.log* 2>/dev/null
  $vp secret list; $vp connect list; $vp op list 2>&1; $vp list; $vp store list 2>&1
  catalog
  for path in state stores op audit; do uapi "$ui/api/$path"; done
  curl -s "$ui/" "$ui/app.js"
})
check "oauth2 leak: no client secret, refresh or access token in logs, listings, the catalog, vp op list or the owner page" "0" \
  "$(grep -cF -e "$oa_secret" -e or_mock_ -e oa_mock_ -e "$verifier" <<<"$oa_leak")"
check "oauth2 leak: vp op list and the catalog never offer the items' fields" "0" \
  "$({ $vp op list 2>/dev/null; catalog; } | grep -cF -e "$(store_of oa-loop)/" -e "$(store_of oa-paste)/" -e "$(store_of oa-google)/")"
check "oauth2 leak: no token, client secret or PKCE verifier on the broker's disk" "" \
  "$(grep -rlaF --exclude-dir=bin --exclude-dir=e2e -e oa_mock_ -e or_mock_ -e "$oa_secret" -e "$verifier" .state | sort | paste -sd' ')"

oa_begin oa-gpre --preset google --auth-url $oa/authorize --token-url $oa/token --client-id pub-gpre
check "oauth2 preset google: asks for offline access and consent, so every sign-in returns a refresh token" "offline consent" \
  "$(python3 -c 'import sys, urllib.parse as u; q = dict(u.parse_qsl(u.urlsplit(sys.argv[1]).query)); print(q.get("access_type"), q.get("prompt"))' "$(oa_open)")"
kill -INT $oa_pid 2>/dev/null; wait $oa_pid 2>/dev/null; exec 7>&-
check "oauth2: a vp connect stopped with Ctrl-C is no longer listed as waiting" "false" \
  "$(uapi $ui/api/state | jq '.health.oauth_waiting | index("oa-gpre") != null')"
oa_begin oa-spre --preset slack --auth-url $oa/authorize --token-url $oa/token --client-id pub-spre-slack --scope channels:read --scope chat:write
open=$(oa_open)
check "oauth2 preset slack: user scopes comma-joined in user_scope, redirect to localhost" "channels:read,chat:write None http://localhost:8790/callback 1" \
  "$(python3 -c 'import sys, urllib.parse as u; q = dict(u.parse_qsl(u.urlsplit(sys.argv[1]).query)); print(q.get("user_scope"), q.get("scope"), q.get("redirect_uri"))' "$open") $(oa_hint http://localhost:8790/callback)"
cb=$(curl -s -o /dev/null -w '%{redirect_url}' "$open")
check "oauth2 localhost: the listener answers on 127.0.0.1 and [::1], refusing a wrong state on both" "400 400 waiting" \
  "$(for h in 127.0.0.1 '[::1]'; do curl -gs -o /dev/null -w '%{http_code} ' "$(oa_forged "${cb/localhost/$h}")"; done)$(oa_waiting)"
curl -gs -o /dev/null "${cb/localhost/[::1]}"
oa_end
check "oauth2 localhost: the flow completes through [::1]" "0 oa_mock_" "$oa_code $(opread "$(store_of oa-spre)/credential" | grep -o '^oa_mock_')"
$vp connect rm oa-spre >/dev/null
check "oauth2 preset slack: the broker callback is refused" "nonzero no-url" \
  "$(timeout 10 $vp connect oauth2 oa-sbr --preset slack --auth-url $oa/authorize --token-url $oa/token --client-id pub-sbr --callback broker </dev/null >/dev/null 2>"$oa_tmp/sbr.err" && echo zero || echo nonzero) $(grep -q code_challenge= "$oa_tmp/sbr.err" && echo url || echo no-url)"
check "oauth2 preset slack: --manifest prints JSON with the localhost redirect, and its old form still does" "json 1" \
  "$($vp connect oauth2 --preset slack --manifest 2>/dev/null | jq -e . >/dev/null && echo json || echo not-json) $($vp connect oauth2 --manifest slack 2>/dev/null | grep -c 'http://localhost:8790/callback')"

if [[ -x .state/bin/aws ]]; then
  (
    source ./fakes/mock-aws-sm.env
    oa_begin oa-aws --client-id post-aws --client-secret-stdin --store aws
    oa_send "$oa_secret"
    curl -s -o /dev/null "$(oa_redirect)"
    oa_end
    aitem=$(store_of oa-aws); aitem=${aitem#aws:}
    arn=$($VP_AWS secretsmanager get-secret-value --secret-id "$aitem" --output json | jq -r .ARN)
    check "oauth2 grants (aws): the item's refresh token and client secret can't be added by its ARN or partial ARN either" "refused refused refused" \
      "$(for src in "aws:$arn#refresh_token" "aws:$arn#client_secret" "aws:${arn%-*}#refresh_token"; do $vp secret add oa-steal-arn "$src" >/dev/null 2>&1 && echo added || echo refused; $vp secret rm oa-steal-arn >/dev/null 2>&1; done | paste -sd' ')"
    $vp connect rm oa-aws >/dev/null 2>&1
  )
fi
oa_begin oa-resalias --client-id pub-resalias --resource https://api.res.example/mcp
curl -s -o /dev/null "$(oa_redirect)"
oa_end
$vp secret add oa-resalias-copy "$($vp secret list | awk -F'\t' '$1 == "oa-resalias" {print $2}')" >/dev/null 2>&1
check "oauth2 resource: a second secret naming the same credential can't be granted to another host than the resource's" "refused" \
  "$($vp grant oa-resalias-copy --machine local --host httpbin.org >/dev/null 2>&1 && echo granted || echo refused)"
revoke_smoke_local 2>/dev/null
$vp secret rm oa-resalias-copy >/dev/null 2>&1; $vp connect rm oa-resalias >/dev/null 2>&1
for n in ../oa-escape oa-dir/sub; do
  timeout 5 $vp connect oauth2 "$n" --auth-url $oa/authorize --token-url $oa/token --client-id t </dev/null >/dev/null 2>&1
  echo "$? $([[ -e .state/oa-escape || -e .state/oauth-flows/oa-dir ]] && echo written || echo nothing)"
  rm -rf .state/oa-escape .state/oauth-flows/oa-dir
done >"$oa_tmp/names"
check "oauth2 names: a connection name with .. or / is refused at once, and nothing is written outside oauth-flows" "1 nothing|1 nothing" \
  "$(paste -sd'|' "$oa_tmp/names")"
check "oauth2 bws: a client secret is refused for Bitwarden, which would see it in argv on every renewal" "1 nothing" \
  "$(BWS_ACCESS_TOKEN=0.fake VP_BWS=$PWD/fakes/fake-bws VP_BWS_PROJECT=5f1c0a8e-1d2b-4c3d-8e4f-5a6b7c8d9e0f $vp connect oauth2 oa-bws --auth-url $oa/authorize --token-url $oa/token --client-id post-bws --client-secret-stdin --store bws <<<"$oa_secret" 2>&1 | grep -c 'Bitwarden takes values only as command-line arguments') $([[ -e .state/oauth-flows/oa-bws ]] && echo written || echo nothing)"
race=()
for i in 1 2 3 4 5 6; do
  timeout 5 $vp connect oauth2 oa-race --auth-url $oa/authorize --token-url $oa/token --client-id pub-race --redirect-uri http://127.0.0.1:18797/callback </dev/null >/dev/null 2>"$oa_tmp/race.$i" &
  race+=($!)
done
sleep 1.5
check "oauth2 race: of several vp connect oauth2 started at once under one name, exactly one waits" "1 5" \
  "$(cat "$oa_tmp"/race.* | grep -c 'Open this link') $(cat "$oa_tmp"/race.* | grep -c 'another vp connect oauth2 oa-race is waiting')"
wait "${race[@]}" 2>/dev/null
oa_bws() { BWS_ACCESS_TOKEN=0.fake-bws-machine-account VP_BWS=$PWD/fakes/fake-bws BWS_CLI=$PWD/fakes/fake-bws VP_BWS_PROJECT=5f1c0a8e-1d2b-4c3d-8e4f-5a6b7c8d9e0f "$@"; }
check "oauth2 bws: a store switch to Bitwarden is refused while a connection holds a client secret, which would then sit in bws argv" "refused" \
  "$(oa_bws $vp store switch bws --dry-run 2>&1 | grep -q 'oa-paste: its tokens move into a new Bitwarden item' && echo moves || echo refused)"
cat >"$oa_tmp/secret-reg.py" <<'PY'
import http.server, json, sys
port = int(sys.argv[1])
class H(http.server.BaseHTTPRequestHandler):
    def reply(self, code, obj):
        body = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)
    def do_GET(self):
        base = f"http://127.0.0.1:{port}"
        self.reply(200, {"issuer": base, "authorization_endpoint": base + "/authorize", "token_endpoint": base + "/token", "registration_endpoint": base + "/register"})
    def do_POST(self):
        self.rfile.read(int(self.headers.get("Content-Length", 0)))
        self.reply(201, {"client_id": "confidential-reg", "client_secret": "MOCK-registered-secret"})
    def log_message(self, *_):
        pass
http.server.HTTPServer(("127.0.0.1", port), H).serve_forever()
PY
python3 "$oa_tmp/secret-reg.py" 18797 & oa_reg=$!
wait_until 5 port_up 18797
oa_bws timeout 8 $vp connect oauth2 oa-regbws --issuer http://127.0.0.1:18797 --store bws </dev/null >/dev/null 2>"$oa_tmp/regbws.err"
check "oauth2 bws: a registration that returns a client secret is refused for Bitwarden before vp waits for a sign-in" "refused" \
  "$(grep -q 'Open this link' "$oa_tmp/regbws.err" && echo waited || echo refused)"
kill $oa_reg 2>/dev/null; rm -f .state/oauth-flows/oa-regbws
mkdir -p '.fake-stores/a/Prod DB'
printf '%s' MOCK-oauth-switch-db >'.fake-stores/a/Prod DB/password'
out=$(VP_FAKE_STORE_A=$PWD/.fake-stores/a $vp store switch fakea --dry-run 2>&1)
printf '%s\n' "$out"
check "oauth2 store switch: a dry run to another store lists every connection that moves, those with a client secret too" "oa-broker oa-google oa-loop oa-owner oa-paste" \
  "$(sed -n 's/^connection \([^:]*\): its tokens move.*/\1/p' <<<"$out" | sort | paste -sd' ')"
mkdir -p .state/oauth-pending && printf 'oa_mock_p\tor_mock_p\tor_mock_q\n' >.state/oauth-pending/oa-paste
out=$(VP_FAKE_STORE_A=$PWD/.fake-stores/a $vp store switch fakea --dry-run 2>&1)
printf '%s\n' "$out"
check "oauth2 store switch: refused while a client-secret connection's renewal waits on the broker's disk" "refused" \
  "$([[ $out == *'oa-paste: renewed tokens still wait'* ]] && echo refused || echo allowed)"
rm -f .state/oauth-pending/oa-paste
curl -s -o /dev/null -X POST $oa/revoke-all
out=$(oa_refresh oa-loop)
check "oauth2 refused refresh: vp connect refresh shows the provider's error and description, and says sign in again" "invalid_grant 1 1" \
  "$(grep -o invalid_grant <<<"$out" | head -1) $(grep -c 'unknown, used or revoked' <<<"$out") $(tr -d '`' <<<"$out" | grep -c 'sign in again with vp connect oauth2 oa-loop')"
h=''
for _ in $(seq $((oa_life * 2))); do
  h=$(oa_health oa-loop)
  [[ $(jq -r .code <<<"$h") == invalid_grant ]] && break
  sleep 1
done
check "oauth2 refused refresh: vp serve's health carries the code, dead, and an error naming it" "invalid_grant true true" \
  "$(jq -r '"\(.code) \(.dead) \(.error | contains("invalid_grant"))"' <<<"$h")"

out=$(oa_refresh oa-owner); code=$?
check "oauth2 slack: a refused refresh (200 with ok false) fails with the provider's error" "invalid_grant failed" \
  "$(grep -o invalid_grant <<<"$out" | head -1) $( ((code)) && echo failed || echo ok)"
curl -s -o /dev/null -d 'client_id=pub-owner-slack&mode=' $oa/fail
oa_name=oa-device
timeout 60 $vp connect oauth2 oa-device --issuer $oa --client-id pub-device --device --resource https://api.example.com/v1 \
  </dev/null >"$oa_tmp/oa-device.out" 2>"$oa_tmp/oa-device.err" &
oa_pid=$!
uc=''
for _ in $(seq 50); do
  uc=$(grep -o 'MOCK-[0-9]*' "$oa_tmp/oa-device.err" | head -1)
  [[ -n $uc ]] && break
  sleep 0.2
done
check "oauth2 device: vp shows the verification URI and user code from the discovered device endpoint" "1" \
  "$(grep -c "Open $oa/device/approve and enter the code $uc" "$oa_tmp/oa-device.err")"
check "oauth2 device: it keeps polling while the code is not entered" "waiting" "$(sleep 2; oa_waiting)"
curl -s -o /dev/null "$oa/device/approve?user_code=$uc"
wait $oa_pid; oa_code=$?
check "oauth2 device: the flow completes once the code is approved, with the resource on the token request" "0 urn:ietf:params:oauth:grant-type:device_code https://api.example.com/v1" \
  "$oa_code $(oa_last | jq -r '"\(.form.grant_type) \(.form.resource)"')"
check "oauth2 resource: a refresh sends the resource again" "refreshed refresh_token https://api.example.com/v1" \
  "$(oa_refresh oa-device | grep -o refreshed) $(oa_last | jq -r '"\(.form.grant_type) \(.form.resource)"')"
check "oauth2 resource: the token can be granted only to the resource's host" "refused granted" \
  "$($vp grant oa-device --machine local --host httpbin.org >/dev/null 2>&1 && echo granted || echo refused) $($vp grant oa-device --machine local --host api.example.com >/dev/null 2>&1 && echo granted || echo refused)"
revoke_smoke_local

oa_name=oa-reg
timeout 60 $vp connect oauth2 oa-reg --issuer $oa --redirect-uri http://127.0.0.1:8790/callback \
  </dev/null >"$oa_tmp/oa-reg.out" 2>"$oa_tmp/oa-reg.err" &
oa_pid=$!
link=$(oa_open)
check "oauth2 registration: with --issuer and no --client-id, vp registers a public client for its redirect URI" "none http://127.0.0.1:8790/callback 1" \
  "$(oa_last | jq -r '"\(.register.token_endpoint_auth_method) \(.register.redirect_uris[0])"') $(grep -c '^Registered client pub-reg-[0-9]* at 127.0.0.1:18795$' "$oa_tmp/oa-reg.err")"
check "oauth2 discovery: the authorization URL comes from the issuer's metadata and carries the registered client" "$oa/authorize client_id=pub-reg" \
  "${link%%\?*} $(grep -o 'client_id=pub-reg' <<<"$link")"
curl -s -o /dev/null -L "$link"
wait $oa_pid; oa_code=$?
check "oauth2 registration: the flow completes and renews with the registered client" "0 refreshed" "$oa_code $(oa_refresh oa-reg | grep -o refreshed)"
check "oauth2 discovery: an issuer whose metadata names another issuer is refused" "1" \
  "$(timeout 20 $vp connect oauth2 oa-bad --issuer $oa/tenant --client-id pub-x </dev/null 2>&1 | grep -c "not $oa/tenant")"

check "oauth2 shared client: --preset linear without --client-id names the missing client ID (vp ships none yet)" "1" \
  "$($vp connect oauth2 oa-lin --preset linear </dev/null 2>&1 | grep -c -- '--client-id is required')"
oa_name=oa-lin
VP_LINEAR_CLIENT_ID=pub-shared timeout 20 $vp connect oauth2 oa-lin --preset linear --redirect-uri http://127.0.0.1:8790/callback \
  </dev/null >"$oa_tmp/oa-lin.out" 2>"$oa_tmp/oa-lin.err" &
oa_pid=$!
check "oauth2 shared client: VP_LINEAR_CLIENT_ID stands in for the shipped Linear client ID" "1" \
  "$(for _ in $(seq 50); do grep -q 'client_id=pub-shared' "$oa_tmp/oa-lin.err" && break; sleep 0.2; done; grep -c 'linear.app/oauth/authorize?.*client_id=pub-shared' "$oa_tmp/oa-lin.err")"
kill $oa_pid 2>/dev/null; wait $oa_pid 2>/dev/null

for c in oa-owner oa-loop oa-paste oa-broker oa-google oa-device oa-reg; do
  store=$(store_of $c)
  $vp connect rm $c >/dev/null
  [[ $real_op ]] || check "oauth2: vp connect rm $c deletes its item" "1" "$(opread "$store/credential" | grep -c ERROR)"
done
kill $oa_mock
rm -rf "$oa_tmp" .state/oauth-flows/oa-*
[[ $real_op ]] || unset VP_OP VP_OP_VAULT

[[ $real_op ]] || export VP_OP=./fakes/fake-op VP_OP_VAULT=fixture-mock
oa_tmp=$(mktemp -d)
python3 fakes/mock-oauth.py 18795 60 & oa_mock=$!
sleep 0.5
oa_begin oa-crash --client-id pub-crash
oa_cb=$(oa_redirect)
curl -s -o /dev/null "$oa_cb"
oa_end
writes_left_2() { [[ $(cat .fake-op/fail-writes 2>/dev/null) == 2 ]]; }
echo 3 >.fake-op/fail-writes
$vp connect refresh oa-crash >/dev/null 2>&1 & oa_renewer=$!
wait_until 10 writes_left_2
kill -KILL $oa_renewer; wait $oa_renewer 2>/dev/null
rm -f .fake-op/fail-writes
check "oauth2 crash: vp killed after the provider rotated the refresh token and 1Password refused the first write, the next renewal still works" "refreshed" \
  "$(oa_refresh oa-crash | grep -o -e refreshed -e invalid_grant | head -1)"
$vp connect rm oa-crash >/dev/null

oa_begin oa-noexp --client-id pub-noexp
curl -s -o /dev/null "$(oa_redirect)"
oa_end
ne_row() { awk -F'\t' '$1 == "oa-noexp" {print ($6 > 0 ? "expiring" : "never"), $7}' .state/oauth.tsv; }
check "oauth2 no expires_in: sign-in with a lifetime makes the token expiring" "expiring 60" "$(ne_row)"
oa_refresh oa-noexp >/dev/null
check "oauth2 no expires_in: a refresh reply without expires_in keeps the connection renewing on its previous lifetime" "expiring 60" "$(ne_row)"
$vp connect rm oa-noexp >/dev/null

source ./fakes/mock-aws-sm.env
kill $oa_mock; wait $oa_mock 2>/dev/null
python3 fakes/mock-oauth.py 18795 20 & oa_mock=$!
wait_until 5 port_up 18795
oa_begin oa-restart --client-id pub-restart --store aws
curl -s -o /dev/null "$(oa_redirect)"
oa_end
rs_item=$(store_of oa-restart)
rs_token() { $VP_AWS secretsmanager get-secret-value --secret-id "${rs_item#aws:}" --output json | jq -r .SecretString | jq -r .credential; }
rs_ph=$($vp grant oa-restart --machine local --host httpbin.org --path '/anything/oa-restart/*' 2>/dev/null | cut -d= -f2)
rs_first=$(rs_token)
check "oauth2 restart: the proxy swaps the connection's first token" "Bearer $rs_first" "$(call GET https://httpbin.org/anything/oa-restart/x "$rs_ph")"
rs_serve=$(pgrep -f 'vp serve --listen' | head -1)
stop_unlocked .state/.lock "$rs_serve"
VP_NO_RELOAD=1 $vp connect refresh oa-restart >/dev/null 2>&1
check "oauth2 restart: the renewal reached the store while the proxy was not reloaded" "renewed" "$([[ $(rs_token) != "$rs_first" ]] && echo renewed || echo stale)"
$vp serve >"$oa_tmp/oa-restart-serve.log" 2>&1 & rs_new=$!
sleep 3
kill $rs_new; wait $rs_new 2>/dev/null
kill -CONT $rs_serve
check "oauth2 restart: a restarted vp serve reloads the proxy, which swaps the token the renewal stored" "Bearer $(rs_token)" \
  "$(call GET https://httpbin.org/anything/oa-restart/x "$rs_ph")"
revoke_smoke_local
$vp connect rm oa-restart >/dev/null
kill $oa_mock; wait $oa_mock 2>/dev/null
python3 fakes/mock-oauth.py 18795 60 & oa_mock=$!
wait_until 5 port_up 18795

receiver_start() {
  local mode=$1
  if [[ $mode == stdin ]]; then
    env -u VP_UI_TOKEN $vp connect oauth2 --receive "$ui/" --listen localhost:18796 --timeout 20 \
      <.state/ui-token >"$oa_tmp/receive-$mode.out" 2>"$oa_tmp/receive-$mode.err" &
  else
    VP_UI_TOKEN=$mode $vp connect oauth2 --receive "$ui/" --listen localhost:18796 --timeout 20 \
      </dev/null >"$oa_tmp/receive-$mode.out" 2>"$oa_tmp/receive-$mode.err" &
  fi
  receiver_pid=$!
  for _ in $(seq 50); do
    grep -q 'OAuth receiver listening' "$oa_tmp/receive-$mode.err" && break
    kill -0 $receiver_pid 2>/dev/null || break
    sleep 0.1
  done
}
receiver_start wrong-owner-token
oa_begin oa-receive --client-id pub-receive --callback loopback --redirect-uri http://127.0.0.1:18796/callback
cb=$(oa_redirect)
receiver_cb=$cb
check "oauth2 receiver: broker has no local callback listener, as on a remote broker" "1" \
  "$(grep -c "can't listen on 127.0.0.1:18796" "$oa_tmp/oa-receive.err")"
check "oauth2 receiver: a wrong owner token fails the handoff without finishing the broker flow" "502 waiting" \
  "$(curl -s -o /dev/null -w '%{http_code}' "$receiver_cb") $(oa_waiting)"
wait $receiver_pid; receiver_code=$?
check "oauth2 receiver: wrong owner token exits nonzero and names authentication and HTTP 401" "failed clear" \
  "$( ((receiver_code)) && echo failed || echo ok) $(grep -q 'owner authentication (HTTP 401)' "$oa_tmp/receive-wrong-owner-token.err" && echo clear || echo unclear)"
receiver_start stdin
check "oauth2 receiver: wrong and missing state are refused over IPv4 and IPv6, both processes keep waiting" "400 400 waiting waiting" \
  "$(curl -s -o /dev/null -w '%{http_code}' "$(oa_forged "$receiver_cb")") $(curl -gs -o /dev/null -w '%{http_code}' "$(oa_stateless "${receiver_cb/127.0.0.1/[::1]}")") $(oa_waiting) $(kill -0 $receiver_pid 2>/dev/null && echo waiting || echo exited)"
check "oauth2 receiver: the valid browser callback hands off without pasting on broker stdin" "200" \
  "$(curl -s -o /dev/null -w '%{http_code}' "$receiver_cb")"
wait $receiver_pid; receiver_code=$?
oa_end
check "oauth2 receiver: receiver exits successfully, broker exchanges with PKCE and stores tokens" "0 0 pub-receive true oa_mock_ or_mock_" \
  "$receiver_code $oa_code $(oa_last | jq -r '[.form.client_id, (.form.code_verifier | length >= 43)] | join(" ")') $(opread "$(store_of oa-receive)/credential" | grep -o '^oa_mock_') $(opread "$(store_of oa-receive)/refresh_token" | grep -o '^or_mock_')"
VP_UI_TOKEN=$ui_tok $vp connect oauth2 --receive "$ui" --listen 127.0.0.1:18796 --timeout 1 \
  </dev/null >"$oa_tmp/receive-timeout.out" 2>"$oa_tmp/receive-timeout.err"
receiver_code=$?
check "oauth2 receiver: timeout exits nonzero and releases its listener" "failed timed-out 000" \
  "$( ((receiver_code)) && echo failed || echo ok) $(grep -q 'timed out' "$oa_tmp/receive-timeout.err" && echo timed-out || echo unclear) $(curl -s --max-time 1 -o /dev/null -w '%{http_code}' "$receiver_cb")"
VP_UI_TOKEN=$ui_tok $vp connect oauth2 --receive "$ui" --listen 0.0.0.0:18796 \
  </dev/null >"$oa_tmp/receive-public.out" 2>"$oa_tmp/receive-public.err"
receiver_code=$?
check "oauth2 receiver: refuses non-loopback listening" "failed loopback" \
  "$( ((receiver_code)) && echo failed || echo ok) $(grep -q 'must use loopback' "$oa_tmp/receive-public.err" && echo loopback || echo unclear)"
receiver_verifier=$(oa_last | jq -r .form.code_verifier)
receiver_state=${cb##*state=}
receiver_authorization=${cb#*code=}; receiver_authorization=${receiver_authorization%%&*}
check "oauth2 receiver: no owner token, callback code/state, verifier or tokens in receiver output or broker logs" "0" \
  "$({ cat "$oa_tmp"/receive-*.out "$oa_tmp"/receive-*.err; cat .state/vp.log .state/audit.log* 2>/dev/null; } | grep -cF -e "$ui_tok" -e wrong-owner-token -e "$receiver_authorization" -e "$receiver_state" -e "$receiver_verifier" -e oa_mock_ -e or_mock_)"
$vp connect rm oa-receive >/dev/null

cg_approve() {
  local code=''
  for _ in $(seq 50); do
    code=$(grep -oE 'CGPT-[0-9]+' "$1" | head -1)
    [[ -n $code ]] && break
    sleep 0.2
  done
  curl -s -o /dev/null -w '%{http_code}' "$oa/api/accounts/deviceauth/approve?user_code=$code"
}
VP_CHATGPT_ISSUER=$oa timeout 60 $vp connect oauth2 cg --preset chatgpt --store aws >"$oa_tmp/cg.out" 2>"$oa_tmp/cg.err" &
cg_pid=$!
check "chatgpt sign-in: vp names the device page and a code, and keeps waiting until it's approved" "1 1 waiting" \
  "$(sleep 1.5; grep -c "Open $oa/codex/device and enter the code CGPT-" "$oa_tmp/cg.err") $(grep -c "Codex CLI's sign-in" "$oa_tmp/cg.err") $(kill -0 $cg_pid 2>/dev/null && echo waiting || echo exited)"
cg_approve "$oa_tmp/cg.err" >/dev/null
wait $cg_pid; cg_code=$?
cg_store=$(store_of cg)
cg_read() { $VP_AWS secretsmanager get-secret-value --secret-id "${cg_store#aws:}" --output json | jq -r .SecretString | jq -r ".$1"; }
check "chatgpt sign-in: the exchange sends the Codex client, its device callback and a verifier; the tokens go to the store" "0 app_EMoamEEZ73f0CkXaXp7hrann $oa/deviceauth/callback true oa_mock_ or_mock_" \
  "$cg_code $(oa_last | jq -r '[.form.client_id, .form.redirect_uri, (.form.code_verifier | length >= 43)] | join(" ")') $(cg_read credential | grep -o 'oa_mock_' | head -1) $(cg_read refresh_token | grep -o '^or_mock_')"
check "chatgpt health: signed in as the account from the id_token, expiry from the access token's exp, Reconnect offered" "acct-mock-7f3a true true" \
  "$(oa_health cg | jq -r --argjson now "$(date +%s)" '[.login, (.expires > $now + 30 and .expires <= $now + 60), .reconnect] | join(" ")')"
r1=$(cg_read refresh_token)
out=$(oa_refresh cg)
check "chatgpt rotation: a refresh sends JSON with the Codex client, stores the new refresh token, and the old one is refused as reused" "refreshed true refresh_token app_EMoamEEZ73f0CkXaXp7hrann new refresh_token_reused" \
  "$(grep -o refreshed <<<"$out") $(oa_last | jq -r '[.json, .form.grant_type, .form.client_id] | join(" ")') $(r2=$(cg_read refresh_token); [[ $r2 == or_mock_* && $r2 != "$r1" ]] && echo new || echo "$r2") $(curl -s -H 'Content-Type: application/json' -d "{\"client_id\":\"app_EMoamEEZ73f0CkXaXp7hrann\",\"grant_type\":\"refresh_token\",\"refresh_token\":\"$r1\"}" $oa/oauth/token | jq -r .error.code)"
check "chatgpt grant: the token is bound to chatgpt.com" "1" \
  "$($vp grant cg --machine local --var CHATGPT_ACCESS_TOKEN --host httpbin.org 2>&1 | grep -c 'limited to chatgpt.com')"
cg_ph=$($vp grant cg --machine local --provider chatgpt | grep -oE 'ph_[A-Za-z0-9_]+' | head -1)
cg_call() { $vp run -- curl -s -X POST -H "Authorization: Bearer $1" https://chatgpt.com/backend-api/codex/responses; }
cg_got=$(cg_call "$cg_ph")
check "chatgpt grant: the proxy swaps the access token and adds the account's chatgpt-account-id header" "oa_mock_ acct-mock-7f3a" \
  "$(jq -r '.received.Authorization | @base64d | @base64d' <<<"$cg_got" | grep -o 'oa_mock_' | head -1) $(jq -r '.received["Chatgpt-Account-Id"] | values | @base64d | @base64d' <<<"$cg_got")"
check "chatgpt grant: a request without the placeholder gets no account header, and the machine never sees the real token" "none 0" \
  "$(cg_call nothing-to-swap | jq -r '.received["Chatgpt-Account-Id"] // "none"') $(grep -c oa_mock_ <<<"$cg_got")"
cg_start=$(uapi -X POST -d 'name=cg-page&preset=chatgpt&origin=http://127.0.0.1:9095' $ui/api/oauth/start)
check "chatgpt owner page: the start answers the device page and a code, and the sign-in waits" "$oa/codex/device true waiting" \
  "$(jq -r '[.url, (.code | startswith("CGPT-"))] | join(" ")' <<<"$cg_start") $(uapi -X POST -d name=cg-page $ui/api/oauth/device | jq -r .state)"
curl -s -o /dev/null "$oa/api/accounts/deviceauth/approve?user_code=$(jq -r .code <<<"$cg_start")"
for _ in $(seq 40); do [[ $(uapi -X POST -d name=cg-page $ui/api/oauth/device | jq -r .state) == waiting ]] || break; sleep 0.5; done
check "chatgpt owner page: vp serve finishes the sign-in by itself once it's approved" "connected acct-mock-7f3a" \
  "$(uapi -X POST -d name=cg-page $ui/api/oauth/device | jq -r .state) $(oa_health cg-page | jq -r .login)"
cg_again=$(uapi -X POST -d 'name=cg-page&reconnect=1&origin=http://127.0.0.1:9095' $ui/api/oauth/start | jq -r .code)
uapi -X POST -d 'name=cg-page&cancel=1' $ui/api/oauth/device >/dev/null
check "chatgpt owner page: Reconnect starts a new code, and Cancel stops it without touching the connection" "true unknown acct-mock-7f3a" \
  "$([[ $cg_again == CGPT-* ]] && echo true || echo "$cg_again") $(uapi -X POST -d name=cg-page $ui/api/oauth/device | jq -r .state) $(oa_health cg-page | jq -r .login)"
$vp connect rm cg >/dev/null
$vp connect rm cg-page >/dev/null
kill $oa_mock
rm -rf "$oa_tmp" .state/oauth-flows/oa-receive*
[[ $real_op ]] || unset VP_OP VP_OP_VAULT
check "oauth2 cleanup: the original machine token and seeded grant still work" "Bearer $real_openai" \
  "$(call POST "$url" ph_fixture_openai_7f3a9c4e8b21d605)"
