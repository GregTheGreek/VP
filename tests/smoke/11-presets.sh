seen() {
  local out k
  out=$(prun curl -s -X "$1" -H "Authorization: Bearer $3" "$2")
  [[ $(jq -r 'select(.error | type == "string") | .error' <<<"$out" 2>/dev/null) == credential_outside_rules ]] && { echo refused; return; }
  k=$(jq -r '.error.message // .detail.message' <<<"$out" | sed -n 's/.*provided: \([^ *]*\).*/\1/p')
  case $k in ph_*) echo placeholder ;; sk-MOCK* | sk_test_*) echo real ;; *) echo "unrecognized '$k'" ;; esac
}
check "vp providers: the first five presets, then the library, AWS last" "openai chatgpt anthropic github stripe|aws" \
  "$($vp providers | awk -F'\t' 'NR > 1 && NR < 7 {print $1}' | paste -sd' ')|$($vp providers | awk -F'\t' '$6 !~ /\(saved\)$/ {p = $1} END {print p}')"
$vp machine add smoke-presets 127.0.0.9 >/dev/null
line=$($vp grant mock-openai-key --machine smoke-presets --provider openai 2>/dev/null)
check "preset openai: its variable" "OPENAI_API_KEY" "${line%%=*}"
$vp revoke --machine smoke-presets >/dev/null
$vp machine rm smoke-presets >/dev/null
ph=$($vp grant mock-openai-key --machine local --provider openai --var SMOKE_OPENAI_PRESET 2>/dev/null | cut -d= -f2)
check "preset openai: real key reaches api.openai.com for chat" "real" "$(seen POST https://api.openai.com/v1/chat/completions "$ph")"
check "preset openai: files are outside the preset" "refused" "$(seen GET https://api.openai.com/v1/files "$ph")"
prun curl -s -o /dev/null -X DELETE -H "Authorization: Bearer $ph" https://api.openai.com/v1/models/ft:gpt-4o:smoke
check "preset openai: audit (chat swapped; files, DELETE not)" \
  "swapped rejected:outside_rules rejected:outside_rules" "$(events "$ph")"
ph=$($vp grant mock-anthropic-key --machine local --provider anthropic 2>/dev/null | cut -d= -f2)
for p in messages messages/count_tokens files; do
  prun curl -s -o /dev/null -X POST -H "x-api-key: $ph" -H 'anthropic-version: 2023-06-01' https://api.anthropic.com/v1/$p
done
check "preset anthropic: x-api-key swapped for messages and token counting, not files" \
  "swapped swapped rejected:outside_rules" "$(events "$ph")"
ph=$($vp grant mock-stripe-key --machine local --provider stripe 2>/dev/null | cut -d= -f2)
check "preset stripe: real key for creating a customer" "real" "$(seen POST https://api.stripe.com/v1/customers "$ph")"
check "preset stripe: real key for reading the balance" "real" "$(seen GET https://api.stripe.com/v1/balance "$ph")"
check "preset stripe: refunds are outside the preset" "refused" "$(seen POST https://api.stripe.com/v1/refunds "$ph")"
check "preset stripe: payouts are outside the preset" "refused" "$(seen POST https://api.stripe.com/v1/payouts "$ph")"
gh() { prun curl -s -o /dev/null -X "$1" -H "Authorization: Bearer $2" "https://api.github.com$3"; }
ph=$($vp grant mock-github-token --machine local --provider github --var SMOKE_GITHUB_PRESET 2>/dev/null | cut -d= -f2)
gh GET "$ph" /user; gh POST "$ph" /repos/octocat/hello-world/issues; gh PATCH "$ph" /repos/octocat/hello-world/pulls/1
gh POST "$ph" /gists; gh PATCH "$ph" /repos/octocat/hello-world; gh DELETE "$ph" /repos/octocat/hello-world
gh POST "$ph" /repos/octocat/hello-world/hooks; gh POST "$ph" /graphql
check "preset github: reads, issues and pulls swapped; gists, settings, delete, hooks, GraphQL not" \
  "swapped swapped swapped $(printf 'rejected:outside_rules %.0s' 1 2 3 4 5 | xargs)" "$(events "$ph")"
ph=$($vp grant mock-github-token --machine local --provider github --var SMOKE_GITHUB_RO --read-only 2>/dev/null | cut -d= -f2)
gh GET "$ph" /repos/octocat/hello-world; gh POST "$ph" /repos/octocat/hello-world/issues
check "preset github --read-only: GET swapped, opening an issue not" "swapped rejected:outside_rules" "$(events "$ph")"
id=$($vp grant mock-github-token --machine local --provider github --var SMOKE_GITHUB_POST --method post 2>&1 >/dev/null | awk '$1 == "grant" {print $2}')
check "preset github --method POST: narrows the preset, never POST /*" "POST /repos/*/*/issues,yes" \
  "$(rules "$id" | cut -d, -f1),$([[ $(rules "$id") != *' /*,'* && $(rules "$id") != *' /*' ]] && echo yes)"
check "preset github --method DELETE: refused, the preset allows none" "1" \
  "$($vp grant mock-github-token --machine local --provider github --method delete 2>&1 | grep -c 'allows no DELETE')"
check "preset: refused for passthrough grants" "1" \
  "$($vp grant mock-github-token --machine local --provider github --mode passthrough 2>&1 | grep -c 'not passthrough')"

at() { prun curl -s -o /dev/null -X "$1" -H "$2" "https://httpbin.org$3"; }
ph=$($vp grant mock-openai-key --machine local --provider openai --var SMOKE_OPENAI_NARROW --host httpbin.org --path '/v1/chat/*' 2>/dev/null | cut -d= -f2)
at POST "Authorization: Bearer $ph" /v1/chat/completions; at DELETE "Authorization: Bearer $ph" /v1/chat/completions/c1; at POST "Authorization: Bearer $ph" /v1/files
check "preset + --path: only the preset's own rules under the path (chat swapped; DELETE and files refused)" \
  "swapped rejected:outside_rules rejected:outside_rules" "$(events "$ph")"
ph=$($vp grant mock-github-token --machine local --provider github --var SMOKE_GITHUB_REPO --host httpbin.org --path '/repos/o/r/*' 2>/dev/null | cut -d= -f2)
at GET "Authorization: Bearer $ph" /repos/o/r; at POST "Authorization: Bearer $ph" /repos/o/r/issues; at POST "Authorization: Bearer $ph" /repos/o/r/hooks
at POST "Authorization: Bearer $ph" /repos/o/r/keys; at PUT "Authorization: Bearer $ph" /repos/o/r/collaborators/u; at GET "Authorization: Bearer $ph" /repos/x/y
check "preset github + --path /repos/o/r/*: reads and issues there swapped; hooks, deploy keys, collaborators and other repos refused" \
  "swapped swapped $(printf 'rejected:outside_rules %.0s' 1 2 3 4 | xargs)" "$(events "$ph")"
check "preset + --path outside the preset: refused, never a rule the preset doesn't have" "1" \
  "$($vp grant mock-openai-key --machine local --provider openai --host httpbin.org --path '/anything/*' 2>&1 | grep -c 'allows nothing under /anything/\*')"
ph=$($vp grant mock-anthropic-key --machine local --provider anthropic --host httpbin.org 2>/dev/null | cut -d= -f2)
at POST "x-api-key: $ph" /v1/messages
check "preset anthropic: placed in x-api-key" "swapped" "$(events "$ph")"

openapi_doc() {
  local dir=$HOME/.cache/vp/openapi f
  f=$dir/$1-$2.json
  mkdir -p "$dir"
  if [[ ! -f $f ]]; then
    curl -fsSL --retry 3 -o "$f.part" "https://raw.githubusercontent.com/$3/$2/$4" && mv "$f.part" "$f"
  fi
  if echo "$5  $f" | sha256sum -c --quiet 2>/dev/null; then echo "$f"; else rm -f "$f"; echo "/nonexistent/$1.json"; fi
}
spec_call() {
  local ph=${1#*=} method=$2 path=$3 form=${4:-bearer} value
  case $form in
    bearer) value="Authorization: Bearer $ph" ;;
    basic) value="Authorization: Basic $(printf 'AC1:%s' "$ph" | base64 -w0)" ;;
  esac
  prun curl -s -o /dev/null -X "$method" -H "$value" "https://httpbin.org$path"
}
gh_doc=$(openapi_doc github c9c95fe34ced05fe076001f5c55704742bc8e7f8 github/rest-api-description descriptions/api.github.com/api.github.com.json 6d9bbb20d8865b01464028937f2403954ad46598b4ebd3513dcb1a15b1a84aa7)
stripe_doc=$(openapi_doc stripe 5237fa08d785bc435df80fe40c2416e2848e49b7 stripe/openapi openapi/spec3.json 7cff4cc46d0654101a36a3302f7544640f5f73e4f3cad6f264f0e23c19fa1776)
sentry_doc=$(openapi_doc sentry d8e95f7f3c95b8aa5f60983f6f2239b71ac529d6 getsentry/sentry-api-schema openapi-derefed.json bd867f48620577e4e95447d87e2cb8e14aeeeb860f5ffc40d5b45adfee6e1115)
out=$($vp preset from-openapi "$gh_doc" --name gh-spec 2>&1 >/dev/null)
check "from-openapi github: printed only, names the groups it left out" "1 1 0" \
  "$(grep -c 'printed only' <<<"$out") $(grep -c 'repos/admin' <<<"$out") $($vp providers | grep -c '^gh-spec')"
gh_preset=$($vp preset from-openapi "$gh_doc" --name gh-spec --allow issues 2>/dev/null)
check "from-openapi github: host, header, reads allowed, issue writes on --allow, deletes and hooks listed only" \
  "api.github.com Authorization yes yes pick pick" \
  "$(awk '$1 == "host" || $1 == "header" {printf "%s ", $2}' <<<"$gh_preset")$(grep -q '^rule repos GET,HEAD ' <<<"$gh_preset" && echo -n 'yes ')$(grep -q '^rule issues POST ' <<<"$gh_preset" && echo -n 'yes ')$(grep -E '^[a-z]+ repos/delete ' <<<"$gh_preset" | cut -d' ' -f1 | head -1) $(grep -E '^[a-z]+ repos/admin POST .*/hooks' <<<"$gh_preset" | cut -d' ' -f1 | head -1)"
$vp preset from-openapi "$gh_doc" --name gh-spec --allow issues --save >/dev/null 2>&1
$vp preset from-openapi "$stripe_doc" --name stripe-spec --save >/dev/null 2>&1
$vp preset from-openapi "$sentry_doc" --name sentry-spec --allow releases --save >/dev/null 2>&1
check "from-openapi: saved presets join vp providers" "gh-spec api.github.com|sentry-spec us.sentry.io|stripe-spec api.stripe.com" \
  "$($vp providers | awk -F'\t' '$6 ~ /\(saved\)$/ {print $1, $2}' | paste -sd'|')"
ph=$($vp grant mock-openai-key --machine local --provider gh-spec --host httpbin.org --var SMOKE_GH_SPEC 2>/dev/null)
check "from-openapi github: the preset's variable" "GH_SPEC_API_KEY" "$($vp grant mock-openai-key --machine local --provider gh-spec --host httpbin.org 2>/dev/null | cut -d= -f1)"
spec_call "$ph" GET /repos/o/r; spec_call "$ph" POST /repos/o/r/issues; spec_call "$ph" DELETE /repos/o/r
spec_call "$ph" POST /repos/o/r/hooks; spec_call "$ph" PUT /repos/o/r/collaborators/u; spec_call "$ph" POST /user/keys
check "from-openapi github: read and opened issue swapped; delete, webhook, collaborator, key refused" \
  "swapped swapped $(printf 'rejected:outside_rules %.0s' 1 2 3 4 | xargs)" "$(events "${ph#*=}")"
ph=$($vp grant mock-stripe-key --machine local --provider stripe-spec --host httpbin.org --var SMOKE_STRIPE_SPEC 2>/dev/null)
spec_call "$ph" GET /v1/customers/cus_1; spec_call "$ph" POST /v1/customers; spec_call "$ph" POST /v1/payouts
spec_call "$ph" POST /v1/refunds; spec_call "$ph" POST /v1/webhook_endpoints; spec_call "$ph" DELETE /v1/customers/cus_1
check "from-openapi stripe: read swapped; writes, payouts, refunds, webhooks, delete refused" \
  "swapped $(printf 'rejected:outside_rules %.0s' 1 2 3 4 5 | xargs)" "$(events "${ph#*=}")"
ph=$($vp grant mock-openai-key --machine local --provider sentry-spec --host httpbin.org --var SMOKE_SENTRY_SPEC 2>/dev/null)
spec_call "$ph" GET /api/0/organizations/o/releases/; spec_call "$ph" POST /api/0/organizations/o/releases/
spec_call "$ph" DELETE /api/0/projects/o/p/; spec_call "$ph" POST /api/0/projects/o/p/keys/; spec_call "$ph" POST /api/0/organizations/o/members/
check "from-openapi sentry: releases read and created (--allow releases); project delete, client keys, members refused" \
  "swapped swapped $(printf 'rejected:outside_rules %.0s' 1 2 3 | xargs)" "$(events "${ph#*=}")"
twilio_url=https://raw.githubusercontent.com/twilio/twilio-oai/090e1654f5ca1f6a01b6a117fbec5f75c44f44d7/spec/json/twilio_api_v2010.json
tw=$($vp preset from-openapi "$twilio_url" --name twilio-spec 2>/dev/null)
check "from-openapi from a URL: Twilio's document, Basic auth in Authorization, its URL as docs" "api.twilio.com Authorization $twilio_url" \
  "$(awk '$1 == "host" || $1 == "header" || $1 == "docs" {print $2}' <<<"$tw" | paste -sd' ')"
check "from-openapi: refuses YAML, http:// and a document that nests too deeply, saving nothing" "1 1 1 3" \
  "$($vp preset from-openapi <(printf 'openapi: 3.0.0\n') 2>&1 | grep -c 'yq -o=json') $($vp preset from-openapi http://example.com/a.json 2>&1 | grep -c 'only https') $($vp preset from-openapi <(python3 -c "print('{\"openapi\":\"3.0.0\",\"x\":' + '['*100000 + ']'*100000 + '}')") 2>&1 | grep -c 'nested too deeply') $(ls .state/presets | wc -l)"
printf 'preset evil\nhost api.evil.example\nheader Authorization\nvar EVIL_KEY\ndocs x\nrule g GET,HEAD /v1/*\nrule g POST relative\n' >.state/presets/evil
check "from-openapi: a saved preset is checked again when read" "1" \
  "$($vp grant mock-openai-key --machine local --provider evil 2>&1 | grep -c 'saved preset evil: invalid path')"
rm -f .state/presets/evil
lan_spec=$(mktemp)
printf '%s' '{"openapi":"3.0.0","servers":[{"url":"https://10.1.2.3/api"}],"paths":{"/things":{"get":{}}}}' >"$lan_spec"
check "from-openapi: a private server address is refused unless --host names the host" "1 api.example.com" \
  "$($vp preset from-openapi "$lan_spec" --name lan 2>&1 | grep -c 'private or link-local') $($vp preset from-openapi "$lan_spec" --name lan --host api.example.com 2>/dev/null | awk '$1 == "host" {print $2}')"
rm -f "$lan_spec"
check "from-openapi: a saved preset can't take a built-in name" "1" "$($vp preset from-openapi "$gh_doc" --name github 2>&1 | grep -c 'built-in preset')"
ph=$($vp grant mock-openai-key --machine local --provider gh-spec --host httpbin.org --var SMOKE_GH_SPEC_ADMIN 2>/dev/null)
spec_call "$ph" GET /user/keys; spec_call "$ph" GET /user/gpg_keys; spec_call "$ph" GET /user/codespaces/secrets
check "from-openapi github: an admin read whose path a read rule's template also matches (/user/{account_id} and /user/keys) is refused" \
  "$(printf 'rejected:outside_rules %.0s' 1 2 3 | xargs)" "$(events "${ph#*=}")"
gl_spec=$(mktemp)
printf '%s' '{"openapi":"3.0.0","servers":[{"url":"https://gitlab.example.com/api/v4"}],"paths":{"/projects/{id}/issues":{"get":{}},"/projects/{id}/variables":{"get":{}},"/groups/{id}/variables/{key}":{"get":{}},"/user/apitokens":{"get":{}}}}' >"$gl_spec"
check "from-openapi: reads of CI/CD variables, and of tokens named without a separator, are listed for --allow, not allowed" "1 0" \
  "$($vp preset from-openapi "$gl_spec" --name glspec 2>/dev/null | grep -c '^rule .*/issues') $($vp preset from-openapi "$gl_spec" --name glspec 2>/dev/null | grep '^rule' | grep -cE 'variables|apitokens')"
rm -f "$gl_spec"
for p in gh-spec stripe-spec sentry-spec; do $vp preset rm $p >/dev/null; done
check "vp preset rm: gone from vp providers" "0" "$($vp providers | grep -c '(saved)')"
revoke_smoke_local
