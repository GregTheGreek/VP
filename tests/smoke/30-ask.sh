hook_log=.state/ask-hook.jsonl
rm -f "$hook_log"
python3 -I -c '
import http.server, json, sys
class H(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("Content-Length", 0))).decode()
        if " asks for " in body:
            with open(sys.argv[1], "a") as f:
                f.write(json.dumps({"path": self.path, "title": self.headers.get("Title", ""), "click": self.headers.get("Click", ""), "body": body}) + "\n")
        self.send_response(200)
        self.end_headers()
    def log_message(self, *a):
        pass
http.server.HTTPServer(("127.0.0.1", 18796), H).serve_forever()
' "$hook_log" &
hook_pid=$!
for _ in $(seq 50); do (exec 3<>/dev/tcp/127.0.0.1/18796) 2>/dev/null && break; sleep 0.1; done

ask_tok=$($vp machine add smoke-ask 127.0.0.1 | grep -m1 -oE 'vpe_[0-9a-f]+' |
  { read -r c; curl -s -X POST -H "Authorization: Bearer $c" http://127.0.0.1:9094/v1/enroll | awk -F'\t' '$1 == "token" {print $2}'; })
far_tok=$($vp machine add smoke-ask-far 127.0.0.2 | enroll_other)
$vp grant mock-openai-key --machine smoke-ask-far --var SMOKE_ASK_KEY --host httpbin.org --method POST --path /anything/ask/run >/dev/null
schema=$(mktemp)
echo 'SMOKE_ASK_KEY proxy' >"$schema"
agent() { VP_TOKEN=$ask_tok $vp run --schema "$schema" -- sh -c "$1" 2>&1; }
agent_post() { agent "curl -s -g -X ${2:-POST} -H \"Authorization: Bearer \$SMOKE_ASK_KEY\" -w '\n%{http_code}' 'https://httpbin.org$1'" |
  { out=$(cat); echo "${out##*$'\n'} $(jq -r '.error // (.received.Authorization | values | @base64d | @base64d)' <<<"${out%$'\n'*}" 2>/dev/null)"; }; }
agent_msg() { agent "curl -s -g -X ${2:-POST} -H \"Authorization: Bearer \$SMOKE_ASK_KEY\" 'https://httpbin.org$1'" | jq -r .message; }
my_asks() { VP_TOKEN=$ask_tok away list --json | jq -c '.asks'; }
owner_ask() { $vp list --json | jq -c --arg id "$1" '.asks[] | select(.id == $id)'; }
ask_where() { $vp list --json | jq -r --arg k "$1" --arg p "$2" '[.asks[] | select(.machine == "smoke-ask" and .kind == $k and .path == $p)] | last | .id // empty'; }
wait_ask() { local id; for _ in $(seq 40); do id=$(ask_where "$@"); [[ -n $id ]] && { echo "$id"; return; }; sleep 0.25; done; }
hooks() { [[ -f $hook_log ]] && wc -l <"$hook_log" || echo 0; }
hook_after() { (( $(hooks) > $1 )); }
observe_hooks() {
  local count=$1 deadline=$((SECONDS + $2))
  while ((SECONDS < deadline && $(hooks) <= count)); do sleep 0.1; done
}
ask_probe() {
  VP_TOKEN=$ask_tok $vp run --schema /dev/null -- curl -s -X POST -H "Authorization: Bearer $1" -w '\n%{http_code}' "https://httpbin.org$2" |
    { out=$(cat); echo "${out##*$'\n'} $(jq -r .error <<<"${out%$'\n'*}")"; }
}
ask_refused() { [[ $(ask_probe "$1" "$2") == "$3" ]]; }
answer() { uapi -w '\n%{http_code}' -d "$1" $ui/api/ask | { out=$(cat); echo "${out##*$'\n'} $(jq -r '.status // .error' <<<"${out%$'\n'*}" | cut -d';' -f1)"; }; }

check "ask: vp ask notify takes only an https URL, or plain http to loopback" "1|0" \
  "$($vp ask notify http://example.com/x >/dev/null 2>&1; echo $?)|$($vp ask notify http://127.0.0.1:18796/vp-asks >/dev/null; echo $?)"

out=$(agent 'echo started' | paste -sd'|')
id_a=$($vp list --json | jq -r '[.asks[] | select(.machine == "smoke-ask" and .kind == "not_granted")] | last | .id // empty')
check "ask: not_granted tells the agent the owner was asked, and when to retry" \
  "vp: smoke-ask has no grant for mock-openai-key (SMOKE_ASK_KEY).|vp asked the owner for it (ask $id_a). Retry in 60 seconds, then every few minutes: once the owner approves, \`vp run\` gets the grant. \`vp list --json\` shows the ask and the owner's answer under \`asks\`. Don't look for another way to get the key.|not starting sh" \
  "$out"
check "ask: a pending ask names machine, secret, variable and host" \
  "smoke-ask not_granted mock-openai-key SMOKE_ASK_KEY httpbin.org pending" \
  "$(owner_ask "$id_a" | jq -r '"\(.machine) \(.kind) \(.secret) \(.var) \(.proposal.host) \(.status)"')"
check "ask abuse: a not_granted proposal never offers another machine's rules" "[] []" \
  "$(owner_ask "$id_a" | jq -r '"[\(.proposal.keep)] [\(.proposal.keep_grant)]"')"
wait_until 5 hook_after 0
observe_hooks 1 1
check "ask: one notification, naming machine, secret and host, linking the approve page" \
  "1|vp: smoke-ask asks for mock-openai-key|$VP_UI_URL/ask?id=$id_a|1" \
  "$(hooks)|$(jq -r .title "$hook_log")|$(jq -r .click "$hook_log")|$(jq -r .body "$hook_log" | grep -c "smoke-ask asks for mock-openai-key (SMOKE_ASK_KEY) on httpbin.org")"
agent 'echo started' >/dev/null
sleep 1
check "ask: the same refusal again is the same ask, with no second notification" "1 2 1" \
  "$($vp list --json | jq '[.asks[] | select(.machine == "smoke-ask")] | length') $(owner_ask "$id_a" | jq .count) $(hooks)"
check "ask: vp list on the broker shows the pending ask" "1" "$($vp list 2>&1 >/dev/null | grep -c "pending ask $id_a: smoke-ask asks for mock-openai-key as SMOKE_ASK_KEY")"
check "ask: the owner page shows it, with no placeholder, source or value" "pending|0" \
  "$(uapi $ui/api/state | jq -r --arg id "$id_a" '.asks[] | select(.id == $id) | .status')|$(uapi $ui/api/state | jq -c .asks | grep -cF -e ph_ -e 'file:' -e "$real_openai")"
check "ask: the machine sees its own ask and when to retry" "$id_a pending 60" "$(my_asks | jq -r '.[0] | "\(.id) \(.status) \(.retry_after)"')"
check "ask: another machine sees none of this machine's asks" "[]" \
  "$(curl -s --interface 127.0.0.2 -H "Authorization: Bearer $far_tok" 'http://127.0.0.1:9094/v1/list?format=json' | jq -c .asks)"

check "ask abuse: a machine can't answer its own ask, without the owner token or from a registered machine" "401 403" \
  "$(ucode -d "id=$id_a&action=approve&host=httpbin.org&method=POST&path=/anything/ask/run" $ui/api/ask) $(ucode --interface 127.0.0.2 -H "Authorization: Bearer $ui_tok" -d "id=$id_a&action=approve" $ui/api/ask)"
check "ask abuse: an approval never hands over the real value or a placeholder the agent chose" "400 unknown field mode|400 unknown field placeholder" \
  "$(answer "id=$id_a&action=approve&host=httpbin.org&method=POST&path=/x&mode=passthrough")|$(answer "id=$id_a&action=approve&host=httpbin.org&method=POST&path=/x&placeholder=ph_mine")"
check "ask abuse: an approval names what it allows; there is no blanket approve" "400 say what to allow: name a method and a path" \
  "$(answer "id=$id_a&action=approve&host=httpbin.org")"
check "ask abuse: nothing was granted by the refused answers" "pending 0" \
  "$(owner_ask "$id_a" | jq -r .status) $($vp list 2>/dev/null | awk -F'\t' '$2 == "smoke-ask" && $8 !~ /^(revoked|expired)$/' | wc -l)"

retry_log=$(mktemp)
(for i in $(seq 40); do r=$(agent_post /anything/ask/run); echo "$i $r" >>"$retry_log"; [[ $r == "200 "* ]] && break; sleep 0.5; done) &
retry_pid=$!
wait_until 5 test -s "$retry_log"
approved=$(uapi -d "id=$id_a&action=approve&host=httpbin.org&method=POST&path=/anything/ask/run" $ui/api/ask)
id_g=$(jq -r .grant <<<"$approved")
wait $retry_pid
check "ask approve: the stand-in agent's retry succeeds after approval, with nothing restarted" "200 Bearer $real_openai|yes" \
  "$(tail -1 "$retry_log" | cut -d' ' -f2-)|$( (( $(tail -1 "$retry_log" | cut -d' ' -f1) > 1 )) && echo yes || echo no)"
check "ask approve: a grant with the short default expiry" "approved 1" \
  "$(jq -r .status <<<"$approved") $(d=$(( $(jq -r .expires <<<"$approved") - $(date +%s) )); (( d > 3590 && d <= 3600 )) && echo 1 || echo "$d")"
check "ask approve: through vp grant's code: listed, with an issued audit row" "smoke-ask mock-openai-key SMOKE_ASK_KEY proxy httpbin.org POST /anything/ask/run|issued" \
  "$($vp list | awk -F'\t' -v id="$id_g" '$1 "" == id {print $2, $3, $4, $5, $6, $7}')|$($vp audit --grant "$id_g" | awk -F'\t' 'NR == 2 {print $4}')"
check "ask approve: the ask records the grant, and the machine sees approved" "approved $id_g|approved" \
  "$(owner_ask "$id_a" | jq -r '"\(.status) \(.grant)"')|$(my_asks | jq -r --arg id "$id_a" '.[] | select(.id == $id) | .status')"
check "ask approve: an answered ask can't be answered again" "409 ask $id_a was already approved" "$(answer "id=$id_a&action=decline")"

ph=$($vp env smoke-ask | grep '^SMOKE_ASK_KEY=' | cut -d= -f2)
check "ask outside rules: the refusal says the owner was asked and when to retry" \
  "1" "$(agent_msg "/anything/ask/report/$ph?t=$ph" | grep -c 'vp asked the owner to allow it. If the task needs it, retry in 60 seconds')"
id_b=$(wait_ask outside_rules '/anything/ask/report/[redacted]')
check "ask outside rules: recorded with method, host and masked path; never the placeholder" \
  "POST httpbin.org /anything/ask/report/[redacted] /anything/ask/report/?*|0" \
  "$(owner_ask "$id_b" | jq -r '"\(.method) \(.host) \(.path) \(.proposal.path)"')|$(cat .state/asks.tsv "$hook_log" | grep -cF -e "$ph" -e "$real_openai")"
check "ask decline: recorded, and the machine sees declined" "200 declined|declined" \
  "$(answer "id=$id_b&action=decline")|$(my_asks | jq -r --arg id "$id_b" '.[] | select(.id == $id) | .status')"
n=$(hooks)
agent_post "/anything/ask/report/$ph?t=$ph" >/dev/null
sleep 2
check "ask decline: the same request again asks nothing new and notifies nobody" "declined 2|$n" \
  "$(owner_ask "$id_b" | jq -r '"\(.status) \(.count)"')|$(hooks)"

agent_post '/anything/ask/*' GET >/dev/null
id_glob=$(wait_ask outside_rules '/anything/ask/*')
check "ask abuse: a glob the agent sent is never proposed as a rule" "GET []" "$(owner_ask "$id_glob" | jq -r '"\(.proposal.method) [\(.proposal.path)]"')"
agent_post /anything/ask/ok >/dev/null
id_c=$(wait_ask outside_rules /anything/ask/ok)
ph_c=$($vp env smoke-ask | grep '^SMOKE_ASK_KEY=' | cut -d= -f2)
expiry_c=$((SECONDS + 7))
check "ask expiry: approved with a short TTL, the agent's retry works, on the same placeholder and grant" "200 approved true $id_g|200 Bearer $real_openai|$ph_c" \
  "$(answer "id=$id_c&action=approve&host=httpbin.org&method=POST&path=/anything/ask/ok&ttl=6s" | cut -d' ' -f1-2) $(owner_ask "$id_c" | jq -r '.grant == "'"$id_g"'"') $(owner_ask "$id_c" | jq -r .grant)|$(agent_post /anything/ask/ok)|$($vp env smoke-ask | grep '^SMOKE_ASK_KEY=' | cut -d= -f2)"
echo 'SMOKE_ASK_SHORT proxy' >"$schema"
agent 'true' >/dev/null
id_s=$($vp list --json | jq -r '[.asks[] | select(.var == "SMOKE_ASK_SHORT")] | last | .id // empty')
expiry_s=$((SECONDS + 7))
answer "id=$id_s&action=approve&secret=mock-openai-key&host=httpbin.org&method=POST&path=/anything/ask/short&ttl=6s" >/dev/null
short() { agent "curl -s -X POST -H \"Authorization: Bearer \$SMOKE_ASK_SHORT\" -w '\n%{http_code}' https://httpbin.org/anything/ask/short" |
  { out=$(cat); echo "${out##*$'\n'} $(jq -r '.error // (.received.Authorization | values | @base64d | @base64d)' <<<"${out%$'\n'*}" 2>/dev/null)"; }; }
check "ask expiry: a new grant from an ask works, then ends at its TTL with nothing done" "200 Bearer $real_openai" "$(short)"
ph_s=$($vp env smoke-ask | grep '^SMOKE_ASK_SHORT=' | cut -d= -f2)
echo 'SMOKE_ASK_KEY proxy' >"$schema"
wait_until "$((expiry_c - SECONDS))" ask_refused "$ph_c" /anything/ask/ok '403 credential_outside_rules'
check "ask expiry: the added rule ends at its TTL with nothing done; the grant keeps what it had" "403 credential_outside_rules|200 Bearer $real_openai" \
  "$(ask_probe "$ph_c" /anything/ask/ok)|$(agent_post /anything/ask/run)"
wait_until "$((expiry_s - SECONDS))" ask_refused "$ph_s" /anything/ask/short '403 credential_expired'
check "ask expiry: ...and is refused as expired" "403 credential_expired" \
  "$(ask_probe "$ph_s" /anything/ask/short)"

$vp ask notify off >/dev/null
n=$(hooks)
echo 'SMOKE_ASK_QUIET proxy' | VP_TOKEN=$ask_tok $vp run --schema /dev/stdin -- true >/dev/null 2>&1
sleep 1
id_q=$($vp list --json | jq -r '[.asks[] | select(.var == "SMOKE_ASK_QUIET")] | last | .id // empty')
check "ask: with no channel configured the owner page still shows the ask, and nothing is sent" "pending|$n" \
  "$(uapi $ui/api/state | jq -r --arg id "$id_q" '.asks[] | select(.id == $id) | .status')|$(hooks)"
awk -F'\t' -v OFS='\t' -v id="$id_q" '$1 == id {$2 -= 86401} 1' .state/asks.tsv >.state/asks.tsv.new && mv .state/asks.tsv.new .state/asks.tsv
check "ask expiry: an ask unanswered for a day expires, and can't be approved" "expired|410 ask $id_q expired unanswered" \
  "$(owner_ask "$id_q" | jq -r .status)|$(answer "id=$id_q&action=approve&secret=mock-openai-key&host=httpbin.org&method=GET&path=/x")"

$vp ask notify http://127.0.0.1:18796/vp-asks >/dev/null
n=$(hooks)
flood=$(mktemp)
for i in $(seq 40); do echo "SMOKE_FLOOD_$i proxy"; done >"$flood"
VP_TOKEN=$ask_tok $vp run --schema "$flood" -- true >/dev/null 2>&1
VP_TOKEN=$ask_tok $vp run --schema "$flood" -- true >/dev/null 2>&1
sleep 1
check "ask abuse: a flood of refused requests from one machine makes a bounded number of asks and notifications" "5|yes" \
  "$($vp list --json | jq '[.asks[] | select(.machine == "smoke-ask" and .status == "pending")] | length')|$( (( $(hooks) - n <= 5 )) && echo yes || echo no)"
check "ask abuse: past the cap the agent is told the owner was not asked again" "1" \
  "$(VP_TOKEN=$ask_tok $vp run --schema "$flood" -- true 2>&1 | grep -m1 -c 'already has 5 open asks, so the owner was not asked again')"
check "ask abuse: no ask or notification holds a placeholder or value" "0" \
  "$(cat .state/asks.tsv "$hook_log" | grep -cF -e ph_ -e "$real_openai" -e "$real_github")"

ui_ask=http://127.0.0.1:19101 ui_askd=http://127.0.0.1:19102
VP_OWNER=smoke-owner@github $vp serve --interval 3600 --ui 127.0.0.1:19101 2>/dev/null &
ask_ui_pid=$!
for _ in $(seq 50); do curl -s -o /dev/null $ui_ask/ && break; sleep 0.1; done
[[ ${VP_NO_SUDO:-} == 1 ]] || sudo -n sh -c "echo \$\$ >/tmp/vp-smoke-ask-relay.pid; exec python3 fakes/relay.py 19102 19101" >/dev/null 2>&1 &
if [[ ${VP_NO_SUDO:-} != 1 ]]; then
  for _ in $(seq 50); do curl -s -o /dev/null $ui_askd/ && break; sleep 0.1; done
fi
ts_owner=(-H 'Host: broker.tail0smoke.ts.net' -H 'X-Forwarded-Proto: https' -H 'X-Forwarded-For: 100.101.102.103' -H 'Origin: https://broker.tail0smoke.ts.net')
id_ts=$($vp list --json | jq -r '[.asks[] | select(.machine == "smoke-ask" and .status == "pending")] | first | .id // empty')
ts_answer() { local r; r=$(curl -s "${ts_owner[@]}" "$@" -w '\n%{http_code}' -d "id=$id_ts&action=approve&secret=mock-openai-key&host=httpbin.org&method=GET&path=/anything/ask/ts" $ui_askd/api/ask); echo "${r##*$'\n'} $(jq -r '.status // empty' <<<"${r%$'\n'*}")"; }
sudo_check "ask behind tailscale serve: without the owner's login nothing is answered; with it, /ask opens, shows the ask and approves it, no token" \
  "401 |200|200 pending|200 approved|approved" \
  "$(ts_answer)|$(ucode "${ts_owner[@]}" -H 'Tailscale-User-Login: smoke-owner@github' "$ui_askd/ask?id=$id_ts")|$(ucode "${ts_owner[@]}" -H 'Tailscale-User-Login: smoke-owner@github' $ui_askd/api/state) $(curl -s "${ts_owner[@]}" -H 'Tailscale-User-Login: smoke-owner@github' $ui_askd/api/state | jq -r --arg id "$id_ts" '.asks[] | select(.id == $id) | .status')|$(ts_answer -H 'Tailscale-User-Login: smoke-owner@github')|$(owner_ask "$id_ts" | jq -r .status)"
kill $ask_ui_pid 2>/dev/null
[[ ${VP_NO_SUDO:-} == 1 ]] || sudo -n kill "$(cat /tmp/vp-smoke-ask-relay.pid 2>/dev/null)" 2>/dev/null

awk -F'\t' '$3 != "smoke-ask"' .state/asks.tsv >.state/asks.tsv.new && mv .state/asks.tsv.new .state/asks.tsv
$vp grant mock-openai-key --machine smoke-ask --var SMOKE_ASK_KEY --host httpbin.org --method POST --path /anything/ask/perm >/dev/null
agent_post /anything/ask/more >/dev/null
id_p=$(wait_ask outside_rules /anything/ask/more)
expiry_p=$((SECONDS + 7))
answer "id=$id_p&action=approve&host=httpbin.org&method=POST&path=/anything/ask/more&ttl=6s" >/dev/null
check "ask approve: the added rule works at once, and the lasting grant keeps its placeholder" "200 Bearer $real_openai|200 Bearer $real_openai" \
  "$(agent_post /anything/ask/more)|$(agent_post /anything/ask/perm)"
ph_p=$($vp env smoke-ask | grep '^SMOKE_ASK_KEY=' | cut -d= -f2)
wait_until "$((expiry_p - SECONDS))" ask_refused "$ph_p" /anything/ask/more '403 credential_outside_rules'
check "ask approve: a short approval for one more path doesn't end the machine's lasting grant when it expires" "403 credential_outside_rules|200 Bearer $real_openai" \
  "$(ask_probe "$ph_p" /anything/ask/more)|$(agent_post /anything/ask/perm)"
agent_post /anything/ask/x FOO >/dev/null
wait_ask outside_rules /anything/ask/x >/dev/null
check "ask: an unusual method is proposed and preselected as it is, never as no method" "FOO yes" \
  "$($vp list --json | jq -r '[.asks[] | select(.machine == "smoke-ask" and .method == "FOO")] | last | .proposal.method') $(node -e "$(sed -n '/^function askMethods/,/^}/p' ../crates/vp/src/ui/app.js); console.log(askMethods('FOO').includes('FOO') ? 'yes' : 'no')")"
echo 'SMOKE_ASK_GONE proxy' | VP_TOKEN=$ask_tok $vp run --schema /dev/stdin -- true >/dev/null 2>&1
id_r=$($vp list --json | jq -r '[.asks[] | select(.var == "SMOKE_ASK_GONE")] | last | .id // empty')
$vp revoke --machine smoke-ask >/dev/null
check "ask: once the machine is revoked its pending ask can't be approved, so it gets no new grant" "refused 0" \
  "$([[ $(answer "id=$id_r&action=approve&secret=mock-openai-key&host=httpbin.org&method=GET&path=/anything/ask/gone") == 200* ]] && echo granted || echo refused) $($vp list 2>/dev/null | awk -F'\t' '$2 == "smoke-ask" && $8 !~ /^(revoked|expired)$/' | wc -l | tr -d ' ')"
leave_tok=$($vp machine add smoke-ask-leave 127.0.0.1 | grep -m1 -oE 'vpe_[0-9a-f]+' |
  { read -r c; curl -s -X POST -H "Authorization: Bearer $c" http://127.0.0.1:9094/v1/enroll | awk -F'\t' '$1 == "token" {print $2}'; })
echo 'SMOKE_ASK_LEFT proxy' | VP_TOKEN=$leave_tok $vp run --schema /dev/stdin -- true >/dev/null 2>&1
id_l=$($vp list --json | jq -r '[.asks[] | select(.var == "SMOKE_ASK_LEFT")] | last | .id // empty')
VP_TOKEN=$leave_tok ../target/release/vp-machine leave >/dev/null 2>&1
check "ask: a machine that left with vp leave has no asks left to approve, so it gets no new grant" "pending|refused 0 0" \
  "$([[ -n $id_l ]] && echo pending)|$([[ $(answer "id=$id_l&action=approve&secret=mock-openai-key&host=httpbin.org&method=GET&path=/anything/ask/left") == 200* ]] && echo granted || echo refused) $($vp list --json | jq --arg id "$id_l" '[.asks[] | select(.id == $id)] | length') $($vp list 2>/dev/null | awk -F'\t' '$2 == "smoke-ask-leave" && $8 !~ /^(revoked|expired)$/' | wc -l | tr -d ' ')"
$vp machine rm smoke-ask-leave >/dev/null
check "ask: vp ask notify refuses plain http whose loopback name is only the URL's user part" "1|1" \
  "$($vp ask notify 'http://localhost:1@example.com/x' >/dev/null 2>&1; echo $?)|$($vp ask notify 'http://127.0.0.1:1@example.com/x' >/dev/null 2>&1; echo $?)"

check "ask: vp ask notify refuses any URL with a user part, https too" "1" "$($vp ask notify 'https://user@example.com/x' >/dev/null 2>&1; echo $?)"

slack_url=http://127.0.0.1:18796/services/T0SMOKE/B0SMOKE/slackSmokeHookToken
slack_set=$($vp ask notify --slack "$slack_url" 2>&1; echo "exit $?")
check "ask: vp ask notify --slack sets a Slack webhook and shows only that one is set, never its URL" "0|0|1" \
  "$(grep -c "$slack_url" <<<"$slack_set")|$($vp ask notify 2>&1 | grep -c -e slackSmokeHookToken -e 127.0.0.1)|$($vp ask notify 2>&1 | grep -c 'Slack webhook')"
check "ask: the Slack webhook URL is kept readable by vp only" "600" "$(stat -c %a .state/ask-webhook)"
check "ask: a refused --slack URL is not echoed back" "1|0" \
  "$($vp ask notify --slack 'http://slackSmokeBad@example.com/x' >/dev/null 2>&1; echo $?)|$($vp ask notify --slack 'http://slackSmokeBad@example.com/x' 2>&1 | grep -c slackSmokeBad)"
slack_tok=$($vp machine add smoke-ask-slack 127.0.0.1 | grep -m1 -oE 'vpe_[0-9a-f]+' |
  { read -r c; curl -s -X POST -H "Authorization: Bearer $c" http://127.0.0.1:9094/v1/enroll | awk -F'\t' '$1 == "token" {print $2}'; })
$vp grant mock-openai-key --machine smoke-ask-slack --var SMOKE_ASK_KEY --host httpbin.org --method GET --path /anything/ask/slack >/dev/null
n=$(hooks)
VP_TOKEN=$slack_tok $vp run --schema "$schema" -- sh -c "curl -s -g -X POST -H \"Authorization: Bearer \$SMOKE_ASK_KEY\" 'https://httpbin.org/anything/<!channel>/<https://evil.example|x>'" >/dev/null 2>&1
id_s=$(for _ in $(seq 40); do i=$($vp list --json | jq -r '[.asks[] | select(.machine == "smoke-ask-slack" and .kind == "outside_rules")] | last | .id // empty'); [[ -n $i ]] && { echo "$i"; break; }; sleep 0.25; done)
wait_until 5 hook_after "$n"
observe_hooks "$((n + 1))" 1
slack_msg=$(tail -n +$((n + 1)) "$hook_log")
check "ask via Slack: one JSON message to the webhook naming machine, secret, host and path, linking the approve page" \
  "1|/services/T0SMOKE/B0SMOKE/slackSmokeHookToken|text|1|1" \
  "$(wc -l <<<"$slack_msg" | tr -d ' ')|$(jq -r .path <<<"$slack_msg")|$(jq -r '.body | fromjson | keys | join(",")' <<<"$slack_msg")|$(jq -r '.body | fromjson | .text' <<<"$slack_msg" | grep -cF 'vp: `smoke-ask-slack` asks for `mock-openai-key` (`SMOKE_ASK_KEY`) on `httpbin.org` for a `POST` request to `')|$(jq -r '.body | fromjson | .text' <<<"$slack_msg" | grep -cF "<$VP_UI_URL/ask?id=$id_s|")"
check "ask abuse via Slack: a path with <!channel> or <https://evil|x> arrives escaped, so it can't mention or link" "1|0|1" \
  "$($vp list --json | jq -r --arg id "$id_s" '.asks[] | select(.id == $id) | .path' | grep -c '<!channel>')|$(jq -r '.body | fromjson | .text' <<<"$slack_msg" | grep -c -e '<!' -e '<https://evil')|$(jq -r '.body | fromjson | .text' <<<"$slack_msg" | grep -cF '&lt;!channel&gt;/&lt;https://evil.example|x&gt;')"
check "ask abuse via Slack: no placeholder or value in the message, and the webhook URL nowhere vp shows or logs" "0|0" \
  "$(grep -cF -e ph_ -e "$real_openai" <<<"$slack_msg")|$({ $vp list; $vp list --json; uapi $ui/api/state; $vp audit; cat .state/asks.tsv .state/events.tsv; cat .state/e2e/*.broker.log 2>/dev/null; } 2>&1 | grep -c slackSmokeHookToken)"
n=$(hooks)
VP_TOKEN=$slack_tok $vp run --schema "$schema" -- sh -c "curl -s -g -X PUT -H \"Authorization: Bearer \$SMOKE_ASK_KEY\" 'https://httpbin.org/anything/%20https://evil.example/approve%20*bold*%20_it_%20~s~%20%60tick%60%20%E2%80%A8Approved%20by%20owner%20%E2%80%AEtxt'" >/dev/null 2>&1
wait_until 5 hook_after "$n"
observe_hooks "$((n + 1))" 3
slack_text=$(tail -n +$((n + 1)) "$hook_log" | jq -r '.body | fromjson | .text')
check "ask abuse via Slack: the path can't add a bare link, mrkdwn formatting or a line or direction break beside the approve link" "1|0|0|0" \
  "$(grep -c 'Approve or decline' <<<"$slack_text")|$(sed 's/`[^`]*`//g' <<<"$slack_text" | grep -c -e 'https://evil' -e '\*bold\*' -e '_it_' -e '~s~')|$(grep -c $'\xe2\x80\xa8' <<<"$slack_text")|$(grep -c $'\xe2\x80\xae' <<<"$slack_text")"
for u in 'https://HOOKS.SLACK.COM/services/T0SMOKE/B0SMOKE/x' 'https://hooks.slack.com:443/services/T0SMOKE/B0SMOKE/x' 'https://hooks.slack.com./services/T0SMOKE/B0SMOKE/x'; do
  if $vp ask notify "$u" >/dev/null 2>&1; then head -c 6 .state/ask-webhook; echo; else echo refused; fi
done >/tmp/vp-smoke-slack-spellings
check "ask: hooks.slack.com in capitals, with :443 or with a trailing dot is saved as Slack or refused, never as an ntfy hook" "0" \
  "$(grep -cv -e '^slack $' -e '^refused$' /tmp/vp-smoke-slack-spellings)"
$vp ask notify http://127.0.0.1:18796/vp-ntfy >/dev/null
n=$(hooks)
VP_TOKEN=$slack_tok $vp run --schema "$schema" -- sh -c "curl -s -X DELETE -H \"Authorization: Bearer \$SMOKE_ASK_KEY\" https://httpbin.org/anything/ask/ntfy-again" >/dev/null 2>&1
wait_until 5 hook_after "$n"
observe_hooks "$((n + 1))" 2
check "ask: plain vp ask notify URL still sends the ntfy format after Slack was set" "1|/vp-ntfy|vp: smoke-ask-slack asks for mock-openai-key" \
  "$(( $(hooks) - n ))|$(tail -1 "$hook_log" | jq -r .path)|$(tail -1 "$hook_log" | jq -r .title)"
$vp revoke --machine smoke-ask-slack >/dev/null 2>&1; $vp machine rm smoke-ask-slack >/dev/null 2>&1

kill $hook_pid 2>/dev/null
$vp ask notify off >/dev/null
for m in smoke-ask smoke-ask-far; do $vp revoke --machine $m >/dev/null; $vp machine rm $m >/dev/null; done
rm -f "$schema" "$retry_log" "$flood" "$hook_log"
