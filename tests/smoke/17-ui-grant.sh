get_from_other() { $vp run -- curl -s --interface 127.0.0.2 -x "http://vp:$other_tok@127.0.0.1:8080" -H "Authorization: Bearer $1" $url | jq -r '.error // (.received.Authorization | values | @base64d | @base64d)'; }
other_tok=$($vp machine add smoke-ui-new 127.0.0.2 | enroll_other)
check "ui create: refused without the token, and from a registered machine" "401 403" \
  "$(ucode -d 'secret=mock-openai-key' $ui/api/grant) $(ucode --interface 127.0.0.2 -H "Authorization: Bearer $ui_tok" -d 'secret=mock-openai-key' $ui/api/grant)"
made=$(uapi -d 'secret=mock-openai-key&machine=smoke-ui-new&var=SMOKE_UI_OPENAI&host=httpbin.org&method=POST&path=/anything/openai/*&ttl=1h' $ui/api/grant)
id_new=$(jq -r .id <<<"$made")
ph=$($vp env smoke-ui-new | grep '^SMOKE_UI_OPENAI=' | cut -d= -f2)
check "ui grant: answers with ID and variable, never the placeholder" "SMOKE_UI_OPENAI 0" "$(jq -r .var <<<"$made") $(grep -c ph_ <<<"$made")"
check "ui grant: expires in the chosen TTL" "1" "$(d=$(( $(jq -r .expires <<<"$made") - $(date +%s) )); (( d > 3590 && d <= 3600 )) && echo 1 || echo "$d")"
check "ui grant: placeholder swapped from its machine on a rule the page set" "200 Bearer $real_openai" "$(from_other "$ph")"
check "ui grant: a method outside its rules is refused" "credential_outside_rules" "$(get_from_other "$ph")"
check "ui grant: listed like a CLI grant" "smoke-ui-new mock-openai-key SMOKE_UI_OPENAI proxy httpbin.org POST /anything/openai/*" \
  "$($vp list | awk -F'\t' -v id="$id_new" '$1 "" == id {print $2, $3, $4, $5, $6, $7}')"
check "ui grant: issued in the audit timeline" "issued" "$(uapi "$ui/api/audit?grant=$id_new" | jq -r '.rows | last | .event')"
check "ui grant: a second grant for the variable says which one it replaces" "$id_new" \
  "$(uapi -d 'secret=mock-openai-key&machine=smoke-ui-new&var=SMOKE_UI_OPENAI&host=httpbin.org' $ui/api/grant | jq -r .replaces)"
check "ui grant: the replaced grant is revoked, its placeholder refused" "revoked credential_revoked" \
  "$($vp list | awk -F'\t' -v id="$id_new" '$1 "" == id {print $8}') $(get_from_other "$ph")"
check "ui grant: preset, read-only" "GITHUB_TOKEN GET,HEAD /*" \
  "$(id=$(uapi -d 'secret=mock-github-token&machine=smoke-ui-new&provider=github&read_only=1' $ui/api/grant | jq -r .id)
     uapi $ui/api/state | jq -r --arg id "$id" '.grants[] | select(.id == $id) | "\(.var) \(.rules)"')"
pt=$(uapi -d 'secret=mock-webhook-secret&machine=local&mode=passthrough&var=SMOKE_UI_TOKEN' $ui/api/grant)
check "ui grant: passthrough" "passthrough SMOKE_UI_TOKEN" "$(jq -r '"\(.mode) \(.var)"' <<<"$pt")"
before=$(date +%s)
check "ui grant: passthrough released to vp run" "released" \
  "$(echo 'SMOKE_UI_TOKEN passthrough' | $vp run --schema /dev/stdin -- true 2>/dev/null; sleep 0.5
     $vp audit --grant "$(jq -r .id <<<"$pt")" | awk -F'\t' '$4 == "released" {print $4}' | tail -1)"
check "ui: a passthrough release counts as used" "ok" \
  "$(recent "$(uapi $ui/api/state | jq --arg id "$(jq -r .id <<<"$pt")" '.grants[] | select(.id == $id) | .used')")"
$vp revoke "$(jq -r .id <<<"$pt")" >/dev/null
check "ui grant: the CLI's checks refuse bad input (wildcard host, unknown machine, passthrough rules)" \
  "400 invalid host|400 unknown machine|400 --host, --method" \
  "$(for b in 'host=*.github.com&machine=smoke-ui-new' 'host=httpbin.org&machine=nope' 'mode=passthrough&host=httpbin.org&machine=smoke-ui-new'; do
      r=$(curl -s -w '\n%{http_code}' -H "Authorization: Bearer $ui_tok" -d "secret=mock-openai-key&$b" $ui/api/grant)
      echo "${r##*$'\n'} $(jq -r .error <<<"${r%$'\n'*}" | cut -d: -f1 | cut -c1-16 | sed 's/ *$//')"; done | paste -sd'|')"
check "ui grant: an agent label or a chosen placeholder is refused" "400 400" \
  "$(for f in agent=x placeholder=ph_mine; do uapi -o /dev/null -w '%{http_code} ' -d "secret=mock-openai-key&machine=smoke-ui-new&host=httpbin.org&$f" $ui/api/grant; done | sed 's/ $//')"
ops=$(uapi $ui/api/op)
stripe_ref='op://fixture-mock/str1/live/secret key'
fake_vault_check "ui 1Password: fields by readable name, no values" "fixture-mock › Stripe ✨ › live › secret key|0" \
  "$(jq -r --arg r "$stripe_ref" '.fields[] | select(.ref == $r) | .name' <<<"$ops")|$(grep -c MOCK-op <<<"$ops")"
check "ui 1Password: add a field as a secret" '{"secret":"smoke-ui-stripe"}' \
  "$(uapi --data-urlencode name=smoke-ui-stripe --data-urlencode "ref=$stripe_ref" $ui/api/secret)"
check "ui 1Password: stored as vp secret add would" "smoke-ui-stripe	op:$stripe_ref" "$($vp secret list | grep '^smoke-ui-stripe')"
fake_vault_check "ui 1Password: an added field shows only its secret name" "smoke-ui-stripe 0" \
  "$(uapi $ui/api/op | jq -r '.fields[] | select(.name | test("Stripe")) | .secret') $(uapi $ui/api/op | grep -c 'str1')"
check "ui 1Password: no existing name is repointed, no non-1Password source" "409 400" \
  "$(uapi -o /dev/null -w '%{http_code}' --data-urlencode name=mock-openai-key --data-urlencode "ref=$stripe_ref" $ui/api/secret) $(uapi -o /dev/null -w '%{http_code}' -d 'name=smoke-ui-x&ref=file:/etc/passwd' $ui/api/secret)"
check "ui 1Password: grant on the new secret with a preset" "STRIPE_SECRET_KEY 1" \
  "$(uapi -d 'secret=smoke-ui-stripe&machine=smoke-ui-new&provider=stripe' $ui/api/grant | jq -r .var) $(grep -c 'secret_ref: "op://fixture-mock/str1/live/secret key"' .state/iron-proxy.yaml)"
check "ui create: state holds no placeholder, source or value" "0" \
  "$(uapi $ui/api/state | grep -cF -e ph_ -e 'op:' -e 'file:' -e MOCK-op -e MOCK-bws -e "$real_openai" -e "$real_webhook")"
$vp revoke --machine smoke-ui-new >/dev/null
$vp machine rm smoke-ui-new >/dev/null
$vp secret rm smoke-ui-stripe >/dev/null
other_tok=$($vp machine add smoke-ui-item 127.0.0.2 | enroll_other)
$vp secret add smoke-bk-pass 'op:op://fixture-mock/Bookshelf/password' >/dev/null
$vp secret add smoke-bk-session 'op:op://fixture-mock/Bookshelf/session cookie' >/dev/null
fake_vault_check "ui item: fields added from one 1Password item share one item key, never its reference" "1 2 true" \
  "$(uapi $ui/api/op | jq -r '[.fields[] | select(.secret == "smoke-bk-pass" or .secret == "smoke-bk-session") | .item] | "\(unique | length) \(length) \(all(test("^[0-9a-f]{16}$")))"')"
fake_vault_check "ui item: the 1Password item's website names the host" "httpbin.org" "$(uapi "$ui/api/website?secret=smoke-bk-pass" | jq -r .host)"
fake_vault_check "vp grant: several secrets at once, each its own grant on the item's website" "2 SMOKE_BK_PASS SMOKE_BK_SESSION 2" \
  "$(out=$(VP_OP=./fakes/fake-op VP_OP_VAULT=fixture-mock $vp grant smoke-bk-pass smoke-bk-session --machine local 2>&1); echo "$(grep -c '^SMOKE_BK_[A-Z]*=ph_' <<<"$out") $(grep -o '^SMOKE_BK_[A-Z]*' <<<"$out" | paste -sd' ') $(grep -c 'created: secret smoke-bk-[a-z]* as SMOKE_BK_[A-Z]* for httpbin.org' <<<"$out")")"
check "vp grant: --var is refused for several secrets, and nothing is granted" "1 0" \
  "$($vp grant smoke-bk-pass smoke-bk-session --machine local --var ONE 2>&1 | grep -c 'grant several secrets without them') $($vp list | awk -F'\t' '$4 == "ONE" && $8 == "active"' | wc -l)"
revoke_smoke_local
export VP_FAKE_STORE_A=$PWD/.fake-stores/a
fa=$VP_FAKE_STORE_A/Shelf
mkdir -p "$fa" && printf MOCK-fakea-shelf-pass >"$fa/password" && printf MOCK-fakea-shelf-session >"$fa/session cookie" && printf https://httpbin.org/anything/shelf >"$fa/.website"
$vp secret add smoke-shelf-pass fakea:Shelf/password >/dev/null
$vp secret add smoke-shelf-session 'fakea:Shelf/session cookie' >/dev/null
item=$(uapi -d 'secret=smoke-shelf-pass&secret=smoke-shelf-session&machine=smoke-ui-item&header=Cookie' $ui/api/grant)
check "ui item: one request grants every field, each in its own variable, on the item's website" "SMOKE_SHELF_PASS httpbin.org|SMOKE_SHELF_SESSION httpbin.org" \
  "$(jq -r '[.grants[] | "\(.var) \(.host)"] | join("|")' <<<"$item")"
bk_ph=$($vp env smoke-ui-item | grep '^SMOKE_SHELF_SESSION=' | cut -d= -f2)
bk_cookie() { $vp run -- curl -s --interface 127.0.0.2 -x "http://vp:$other_tok@127.0.0.1:8080" -H "Cookie: sid=$1" https://httpbin.org/anything/shelf | jq -r '.error // "\(.received.Cookie | @base64d | @base64d) \(.headers.Cookie)"'; }
check "ui item: a session cookie placeholder is swapped in the Cookie header, and the machine sees only its placeholder" "sid=MOCK-fakea-shelf-session sid=$bk_ph" "$(bk_cookie "$bk_ph")"
$vp revoke "$(jq -r '.grants[] | select(.var == "SMOKE_SHELF_PASS") | .id' <<<"$item")" >/dev/null
check "ui item: revoking one field's grant leaves the item's other fields granted" "sid=MOCK-fakea-shelf-session sid=$bk_ph" "$(bk_cookie "$bk_ph")"
$vp revoke --machine smoke-ui-item >/dev/null
$vp machine rm smoke-ui-item >/dev/null
for s in smoke-bk-pass smoke-bk-session smoke-shelf-pass smoke-shelf-session; do $vp secret rm $s >/dev/null; done
rm -rf "$fa"
