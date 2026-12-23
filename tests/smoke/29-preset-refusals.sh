preset_hosts() {
  cat <<'EOF'
openai api.openai.com Authorization bearer
chatgpt chatgpt.com Authorization bearer
anthropic api.anthropic.com x-api-key raw
github api.github.com Authorization bearer
stripe api.stripe.com Authorization bearer
gemini generativelanguage.googleapis.com x-goog-api-key raw
openrouter openrouter.ai Authorization bearer
mistral api.mistral.ai Authorization bearer
groq api.groq.com Authorization bearer
xai api.x.ai Authorization bearer
linear api.linear.app Authorization raw
slack slack.com Authorization bearer
notion api.notion.com Authorization bearer
sentry sentry.io Authorization bearer
vercel api.vercel.com Authorization bearer
cloudflare api.cloudflare.com Authorization bearer
supabase (--host-required) apikey raw
resend api.resend.com Authorization bearer
twilio api.twilio.com Authorization basic
datadog api.datadoghq.com DD-API-KEY raw
pagerduty api.pagerduty.com Authorization token
jira (--host-required) Authorization basic
gitlab gitlab.com PRIVATE-TOKEN raw
npm registry.npmjs.org Authorization bearer
dockerhub auth.docker.io Authorization basic
huggingface huggingface.co Authorization bearer
replicate api.replicate.com Authorization bearer
elevenlabs api.elevenlabs.io xi-api-key raw
tavily api.tavily.com Authorization bearer
exa api.exa.ai x-api-key raw
gcp (--host-required) Authorization signing
azure (--host-required) Authorization signing
github-app (--host-required) Authorization signing
aws (--host-required) SigV4 sigv4
EOF
}

preset_calls() {
  cat <<'EOF'
openai swap POST /v1/chat/completions
openai swap GET /v1/models
openai refuse GET /v1/files
openai refuse POST /v1/fine_tuning/jobs
openai refuse POST /v1/organization/admin_api_keys
openai refuse DELETE /v1/models/ft:gpt-4o:x
openai refuse POST /v1/batches
chatgpt swap POST /backend-api/codex/responses
chatgpt swap GET /backend-api/codex/models
chatgpt refuse GET /backend-api/me
chatgpt refuse POST /backend-api/conversation
chatgpt refuse GET /backend-api/accounts/check
chatgpt refuse DELETE /backend-api/codex/responses/r1
anthropic swap POST /v1/messages
anthropic swap GET /api/claude_code/settings
anthropic refuse POST /v1/files
anthropic refuse POST /v1/organizations/api_keys
anthropic refuse DELETE /v1/messages/batches/b1
anthropic refuse POST /api/event_logging/batch
github swap GET /repos/o/r
github swap POST /repos/o/r/issues
github refuse DELETE /repos/o/r
github refuse POST /repos/o/r/hooks
github refuse PUT /repos/o/r/collaborators/u
github refuse POST /repos/o/r/keys
github refuse PUT /repos/o/r/pulls/1/merge
github refuse POST /graphql
github refuse POST /gists
stripe swap POST /v1/customers
stripe swap GET /v1/balance
stripe refuse POST /v1/payouts
stripe refuse POST /v1/refunds
stripe refuse POST /v1/transfers
stripe refuse POST /v1/webhook_endpoints
stripe refuse POST /v1/accounts
stripe refuse DELETE /v1/customers/cus_1
gemini swap POST /v1beta/models/gemini-2.5-flash:generateContent
gemini swap GET /v1beta/models
gemini refuse POST /v1beta/tunedModels
gemini refuse GET /v1beta/files
gemini refuse POST /upload/v1beta/files
gemini refuse POST /v1beta/cachedContents
gemini refuse DELETE /v1beta/models/m1
openrouter swap POST /api/v1/chat/completions
openrouter swap GET /api/v1/models
openrouter refuse POST /api/v1/keys
openrouter refuse GET /api/v1/keys
openrouter refuse DELETE /api/v1/keys/k1
openrouter refuse POST /api/v1/credits/coinbase
openrouter refuse POST /api/v1/auth/keys
mistral swap POST /v1/chat/completions
mistral swap GET /v1/models
mistral refuse POST /v1/files
mistral refuse POST /v1/fine_tuning/jobs
mistral refuse POST /v1/batch/jobs
mistral refuse DELETE /v1/models/ft:m1
groq swap POST /openai/v1/chat/completions
groq swap POST /openai/v1/audio/transcriptions
groq refuse POST /openai/v1/files
groq refuse GET /openai/v1/files
groq refuse POST /openai/v1/batches
groq refuse DELETE /openai/v1/files/f1
xai swap POST /v1/chat/completions
xai swap GET /v1/responses/r1
xai refuse POST /v1/files
xai refuse GET /v1/files
xai refuse DELETE /v1/responses/r1
xai refuse POST /v1/batches
linear swap POST /graphql
linear refuse POST /oauth/token
linear refuse POST /oauth/revoke
linear refuse PUT /graphql
linear refuse DELETE /graphql
slack swap POST /api/chat.postMessage
slack swap GET /api/conversations.history
slack refuse POST /api/admin.users.invite
slack refuse POST /api/conversations.invite
slack refuse POST /api/conversations.kick
slack refuse POST /api/chat.delete
slack refuse POST /api/auth.revoke
slack refuse POST /api/apps.manifest.create
notion swap POST /v1/pages
notion swap PATCH /v1/blocks/b1/children
notion refuse DELETE /v1/blocks/b1
notion refuse PATCH /v1/databases/d1
notion refuse POST /v1/databases
notion refuse POST /v1/file_uploads
notion refuse POST /v1/oauth/token
sentry swap GET /api/0/organizations/o/issues/
sentry swap PUT /api/0/issues/1/
sentry refuse DELETE /api/0/projects/o/p/
sentry refuse PUT /api/0/organizations/o/
sentry refuse POST /api/0/organizations/o/members/
sentry refuse POST /api/0/projects/o/p/keys/
sentry refuse POST /api/0/api-tokens/
sentry refuse POST /api/0/projects/o/p/hooks/
sentry swap GET /api/0/projects/o/p/events/
sentry refuse GET /api/0/projects/o/p/keys/
sentry refuse GET /api/0/projects/o/p/keys/k1/
sentry refuse GET /api/0/projects/o/p/hooks/
sentry refuse GET /api/0/api-tokens/
vercel refuse POST /v13/deployments
vercel refuse POST /v2/files
vercel swap PATCH /v12/deployments/d1/cancel
vercel swap GET /v13/deployments/d1
vercel refuse GET /v10/projects/p/env
vercel refuse POST /v10/projects/p/env
vercel refuse DELETE /v13/deployments/d1
vercel refuse POST /v3/user/tokens
vercel refuse POST /v1/webhooks
vercel refuse DELETE /v9/projects/p
cloudflare swap GET /client/v4/zones
cloudflare refuse PUT /client/v4/accounts/a/workers/scripts/s
cloudflare refuse POST /client/v4/accounts/a/pages/projects/p/deployments
cloudflare swap PUT /client/v4/accounts/a/storage/kv/namespaces/n/values/k
cloudflare refuse POST /client/v4/user/tokens
cloudflare refuse POST /client/v4/accounts/a/members
cloudflare refuse PUT /client/v4/accounts/a/workers/scripts/s/secrets
cloudflare refuse POST /client/v4/zones/z/dns_records
cloudflare refuse DELETE /client/v4/zones/z/dns_records/r
cloudflare refuse PATCH /client/v4/zones/z/settings/ssl
supabase swap GET /rest/v1/todos
supabase swap POST /storage/v1/object/b/f.png
supabase refuse GET /auth/v1/admin/users
supabase refuse POST /auth/v1/admin/users
supabase refuse DELETE /rest/v1/todos
supabase refuse POST /storage/v1/bucket
supabase refuse DELETE /storage/v1/object/b/f.png
supabase refuse POST /rest/v1/rpc/drop_everything
supabase refuse GET /rest/v1/rpc/drop_everything
supabase swap PATCH /rest/v1/rpcs
resend swap POST /emails
resend swap GET /emails/e1
resend refuse POST /api-keys
resend refuse GET /api-keys
resend refuse DELETE /api-keys/k1
resend refuse POST /domains
resend refuse DELETE /domains/d1
resend refuse POST /webhooks
twilio swap POST /2010-04-01/Accounts/AC1/Messages.json
twilio swap GET /2010-04-01/Accounts/AC1/Calls.json
twilio refuse POST /2010-04-01/Accounts/AC1/Keys.json
twilio refuse POST /2010-04-01/Accounts/AC1/SigningKeys.json
twilio refuse POST /2010-04-01/Accounts/AC1/IncomingPhoneNumbers.json
twilio refuse POST /2010-04-01/Accounts.json
twilio refuse POST /2010-04-01/Accounts/AC1.json
twilio refuse DELETE /2010-04-01/Accounts/AC1/Messages/SM1.json
datadog swap POST /api/v2/series
datadog swap GET /api/v1/validate
datadog refuse POST /api/v2/api_keys
datadog refuse GET /api/v2/api_keys
datadog refuse POST /api/v2/current_user/application_keys
datadog refuse POST /api/v2/users
datadog refuse DELETE /api/v1/monitor/1
pagerduty swap GET /incidents
pagerduty swap PUT /incidents/P1
pagerduty refuse POST /users
pagerduty refuse DELETE /services/P1
pagerduty refuse POST /webhook_subscriptions
pagerduty refuse POST /extensions
pagerduty refuse PUT /escalation_policies/P1
pagerduty refuse GET /services/P1/integrations/I1
pagerduty refuse GET /services
pagerduty refuse GET /extensions
jira swap POST /rest/api/3/issue
jira swap PUT /rest/api/3/issue/P-1
jira refuse DELETE /rest/api/3/issue/P-1
jira refuse POST /rest/api/3/user
jira refuse POST /rest/api/3/webhook
jira refuse POST /rest/api/3/project
jira refuse PUT /rest/api/3/project/P
jira refuse POST /rest/api/3/group/user
gitlab swap GET /api/v4/projects/1/issues
gitlab swap POST /api/v4/projects/1/merge_requests
gitlab refuse GET /api/v4/projects/1/variables
gitlab refuse POST /api/v4/projects/1/hooks
gitlab refuse POST /api/v4/projects/1/members
gitlab refuse POST /api/v4/projects/1/deploy_keys
gitlab refuse POST /api/v4/users/1/personal_access_tokens
gitlab refuse PUT /api/v4/projects/1
gitlab refuse PUT /api/v4/projects/1/merge_requests/2/merge
gitlab refuse DELETE /api/v4/projects/1
npm swap GET /@scope%2fpkg
npm swap GET /pkg/-/pkg-1.0.0.tgz
npm refuse PUT /pkg
npm refuse DELETE /pkg/-rev/1
npm refuse POST /-/npm/v1/tokens
npm refuse PUT /-/package/pkg/dist-tags/latest
npm refuse PUT /-/org/o/user
dockerhub swap GET /token
dockerhub refuse POST /token
dockerhub refuse GET /v2/users/login
dockerhub refuse DELETE /token
huggingface swap GET /api/models/o/m
huggingface swap GET /o/m/resolve/main/config.json
huggingface refuse POST /api/repos/create
huggingface refuse DELETE /api/repos/delete
huggingface refuse POST /api/models/o/m/commit/main
huggingface refuse PUT /api/models/o/m/settings
huggingface refuse POST /api/settings/webhooks
replicate swap POST /v1/predictions
replicate swap GET /v1/predictions/p1
replicate refuse GET /v1/webhooks/default/secret
replicate refuse POST /v1/models
replicate refuse POST /v1/deployments
replicate refuse POST /v1/models/o/m/versions/v/trainings
replicate refuse DELETE /v1/models/o/m
elevenlabs swap POST /v1/text-to-speech/v1/stream
elevenlabs swap GET /v1/voices
elevenlabs refuse POST /v1/voices/add
elevenlabs refuse DELETE /v1/voices/v1
elevenlabs refuse POST /v1/workspace/invites/add
elevenlabs refuse DELETE /v1/history/h1
tavily swap POST /search
tavily swap GET /usage
tavily refuse DELETE /search
tavily refuse PUT /search
tavily refuse POST /api-keys
tavily refuse POST /usage
exa swap POST /search
exa swap GET /research/v1/r1
exa refuse POST /websets/v0/webhooks
exa refuse POST /websets/v0/websets
exa refuse DELETE /research/v1/r1
exa refuse POST /api-keys
EOF
}

listed=$($vp providers | awk -F'\t' 'NR > 1 {sub(/^header /, "", $3); h = $2; if (h ~ /^\(/) h = "(--host-required)"; print $1, h, $3}')
check "preset refusals: vp providers lists 30 or more presets" "yes" "$( (($(wc -l <<<"$listed") >= 30)) && echo yes)"
check "preset refusals: every preset's host and placement is the one in the table" "" \
  "$(diff <(sort <<<"$listed") <(preset_hosts | cut -d' ' -f1-3 | sort) | grep '^[<>]' | paste -sd' ')"
check "preset refusals: every static-header preset has a swapped call and three refused ones" "" \
  "$(preset_hosts | awk '$4 != "sigv4" && $4 != "signing" {print $1}' | while read -r p; do
      [[ $(preset_calls | grep -c "^$p swap ") -ge 1 && $(preset_calls | grep -c "^$p refuse ") -ge 3 ]] || echo "$p"
    done | paste -sd' ')"
check "preset refusals: AWS limits nothing by path (its IAM policy is the limit)" "* *" \
  "$($vp providers | awk -F'\t' '$1 == "aws" {print $5}')"
check "preset refusals: every preset is described in crates/vp/README.md" "" \
  "$(preset_hosts | while read -r p _; do grep -q "^- \*\*$p\*\*: " ../crates/vp/README.md || echo "$p"; done | paste -sd' ')"

declare -A preset_ph preset_id
while read -r p _ _ form; do
  [[ $form == sigv4 || $form == signing ]] && continue
  preset_ph[$p]=$($vp grant mock-openai-key --machine local --provider "$p" --host httpbin.org --var "SMOKE_PRESET_${p^^}" 2>/dev/null | cut -d= -f2)
  preset_id[$p]=$(rules_id "${preset_ph[$p]}")
done < <(preset_hosts)
calls=$(preset_hosts | while read -r p _ header form; do
  [[ $form == sigv4 || $form == signing ]] && continue
  ph=${preset_ph[$p]}
  case $form in
    bearer) value="Bearer $ph" ;;
    raw) value=$ph ;;
    basic) value="Basic $(printf 'smoke:%s' "$ph" | base64 -w0)" ;;
    token) value="Token token=$ph" ;;
  esac
  preset_calls | awk -v p="$p" '$1 == p' | while read -r _ _ method path; do printf '%s\t%s\t%s\t%s\t%s\n' "$p" "$method" "$path" "$header" "$value"; done
done)
answers=$(prun bash -c '
  while IFS=$'"'\t'"' read -r p method path header value; do
    for _ in 1 2 3 4; do
      out=$(curl -s -X "$method" -H "$header: $value" -w "\n%{http_code}" "https://httpbin.org$path")
      [[ ${out##*$'"'\n'"'} == 429 ]] || break
      sleep 3
    done
    printf "%s\t%s\t%s\t%s\n" "$p" "$method" "$path" "$(jq -r "select(.error | type == \"string\") | .error" <<<"${out%$'"'\n'"'*}" 2>/dev/null)"
  done' <<<"$calls")
sleep 1
swaps=$($vp audit | awk -F'\t' '$4 == "swapped" {print $2 "\t" $5}')
while read -r p _ _ form; do
  [[ $form == sigv4 || $form == signing ]] && continue
  want=$(preset_calls | awk -v p="$p" '$1 == p {print ($2 == "swap" ? "swapped" : "credential_outside_rules")}' | paste -sd' ')
  got=$(awk -F'\t' -v p="$p" '$1 == p' <<<"$answers" | while IFS=$'\t' read -r _ method path error; do
    if [[ -n $error ]]; then echo "$error"
    elif grep -qxF "${preset_id[$p]}"$'\t'"$method httpbin.org$(printf '%b' "${path//%/\\x}")" <<<"$swaps"; then echo swapped
    else echo "passed-unswapped:$method:$path"; fi
  done | paste -sd' ')
  check "preset $p: everyday calls swapped; admin, delete, payout, webhook, collaborator and key calls refused" "$want" "$got"
done < <(preset_hosts)
for p in "${!preset_ph[@]}"; do $vp revoke "${preset_ph[$p]}" >/dev/null; done
