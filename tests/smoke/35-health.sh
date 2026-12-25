hs=$PWD/.state/health-smoke
mkdir -p "$hs/store/health-oauth"
cp .state/mgmt-token "$hs/mgmt-token"
sed -e 's/127.0.0.1:8080/127.0.0.1:18081/' -e 's/127.0.0.1:18080/127.0.0.1:18082/' \
  -e 's/127.0.0.1:18443/127.0.0.1:18444/' -e 's/127.0.0.1:9090/127.0.0.1:19090/' \
  -e 's/127.0.0.1:9092/127.0.0.1:19092/' iron-proxy.base.yaml >"$hs/base.yaml"
health_env=(env -i PATH="$PATH" HOME="$HOME" VP_STATE="$hs" VP_BASE="$hs/base.yaml" VP_MGMT=127.0.0.1:19092
  VP_FAKE_STORE_A="$hs/store" VP_HEALTH_INTERVAL=1)
hvp() { "${health_env[@]}" "$vp" "$@"; }
hook=$hs/hook.jsonl
python3 -I -c '
import http.server, json, pathlib, sys, time
root = pathlib.Path(sys.argv[1])
class H(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("Content-Length", 0))).decode()
        if self.path == "/token":
            ready = (root / "oauth-ready").exists()
            reply = {"access_token": "MOCK-health-access", "refresh_token": "MOCK-health-refresh", "expires_in": 3600} if ready else {"error": "temporarily_unavailable", "error_description": "MOCK-health-error <!channel>"}
            self.send_response(200 if ready else 400)
            self.end_headers()
            self.wfile.write(json.dumps(reply).encode())
        else:
            if (root / "hook-fail").exists():
                self.send_response(500)
                self.end_headers()
                return
            if (root / "hook-slow").exists() and "needs attention" in body:
                time.sleep(3)
            with (root / "hook.jsonl").open("a") as f:
                f.write(json.dumps({"title": self.headers.get("Title", ""), "body": body, "path": self.path}) + "\n")
            self.send_response(200)
            self.end_headers()
    def log_message(self, *args):
        pass
http.server.ThreadingHTTPServer(("127.0.0.1", 19796), H).serve_forever()
' "$hs" & health_hook=$!
health_proxy='' health_worker=''
trap 'kill ${health_worker:-} ${health_proxy:-} "$health_hook" 2>/dev/null; rm -rf "$hs"' EXIT
wait_until 5 port_up 19796
hvp apply --no-reload >/dev/null
IRON_MANAGEMENT_API_KEY=$(cat .state/mgmt-token) .state/bin/iron-proxy -config "$hs/iron-proxy.yaml" >"$hs/proxy.log" 2>&1 & health_proxy=$!
wait_until 10 port_up 19092
touch "$hs/backup.crt"
printf 'ok\t%s\n' "$(date +%s)" >"$hs/backup.status"
hvp ask notify http://127.0.0.1:19796/ntfy >/dev/null
"${health_env[@]}" "$vp" serve >"$hs/worker.log" 2>&1 & health_worker=$!
wait_until 5 grep -q 'watching 0 grant' "$hs/worker.log"
health_count() { [[ -f $hook ]] && jq -s --arg s "$1" '[.[] | select(.body | contains($s))] | length' "$hook" || echo 0; }
health_has() { [[ $(health_count "$1") == "$2" ]]; }
mv "$hs/store" "$hs/store-away"
wait_until 6 health_has 'Fake store A store needs attention' 1
sleep 3
check "health: without a UI request, an unavailable store alerts once across repeated polls" "1" "$(health_count 'Fake store A store needs attention')"
mv "$hs/store-away" "$hs/store"
wait_until 6 health_has 'Fake store A store recovered' 1
check "health: store recovery sends one notification" "1" "$(health_count 'Fake store A store recovered')"
printf 'ok\t1\n' >"$hs/backup.status"
wait_until 6 health_has 'Scheduled backups needs attention' 1
printf 'ok\t1\nerror\tMOCK-health-backup-error\n' >"$hs/backup.status"
sleep 3
check "health: stale then failed backups are one incident" "1" "$(health_count 'Scheduled backups needs attention')"
printf 'ok\t%s\n' "$(date +%s)" >"$hs/backup.status"
wait_until 6 health_has 'Scheduled backups recovered' 1
check "health: a successful backup clears the incident" "1" "$(health_count 'Scheduled backups recovered')"
printf 'MOCK-health-access' >"$hs/store/health-oauth/credential"
printf 'MOCK-health-refresh' >"$hs/store/health-oauth/refresh_token"
printf 'health-oauth\toauth2\thttp://127.0.0.1:19796/token\tclient\tfakea:health-oauth\t1\t100\t0\tlogin\t\t1\t\n' >"$hs/oauth.tsv"
wait_until 6 grep -q temporarily_unavailable "$hs/worker.log"
wait_until 6 health_has 'OAuth connection' 1
check "health: a real failed OAuth renewal alerts once" "1" "$(health_count 'OAuth connection')"
touch "$hs/oauth-ready"
stop_unlocked "$hs/.lock" "$health_worker"
hvp machine add health-machine 127.0.0.1 >/dev/null
mkdir -p "$hs/vault" && printf 'MOCK-health-key' >"$hs/vault/health-key"
hvp secret add health-secret fixture:vault/health-key >/dev/null
health_ph=$(hvp grant health-secret --machine health-machine --host httpbin.org --path '/anything/health/*' 2>/dev/null | cut -d= -f2)
sed -i 's|\t/anything/health/\*\t|\tinvalid-health-path\t|' "$hs/grants.tsv"
kill -CONT "$health_worker"
wait_until 8 health_has 'Proxy configuration or connection needs attention' 1
check "health: a refused real proxy config alerts even though its management API still answers" "1 yes" \
  "$(health_count 'Proxy configuration or connection needs attention') $(port_up 19092 && echo yes)"
hvp revoke "$health_ph" >/dev/null
wait_until 8 health_has 'Proxy configuration or connection recovered' 1
check "health: fixing the config sends one recovery" "1" "$(health_count 'Proxy configuration or connection recovered')"
wait_until 70 health_has 'OAuth connection' 2
check "health: successful background OAuth renewal sends one recovery" "1 1" \
  "$(jq -s '[.[] | select(.body | contains("OAuth connection") and contains("needs attention"))] | length' "$hook") $(jq -s '[.[] | select(.body | contains("OAuth connection") and contains("recovered"))] | length' "$hook")"
hvp ask notify --slack http://127.0.0.1:19796/slack >/dev/null
mv "$hs/store" "$hs/store-away"
wait_until 6 health_has 'Fake store A store needs attention' 2
mv "$hs/store-away" "$hs/store"
wait_until 6 health_has 'Fake store A store recovered' 2
check "health: the same transition pair uses the existing Slack JSON channel" "2" \
  "$(jq -s '[.[] | select(.title == "" and (.body | fromjson | .text | contains("Fake store A store")))] | length' "$hook")"
check "health: payloads contain no provider errors, values, placeholders, callback, store path or mention" "0" \
  "$(grep -cF -e MOCK- -e ph_ -e '<!channel>' -e /token -e "$hs" "$hook")"
out=$(VP_BROKER=http://127.0.0.1:1 away list 2>&1 >/dev/null)
check "health: unreachable broker keeps the existing clear one-line machine diagnostic" "1 1" \
  "$(wc -l <<<"$out") $(grep -c 'broker unreachable at http://127.0.0.1:1:.*tell the owner the broker is down' <<<"$out")"
health_at() { [[ -f $hook ]] && jq -s --arg p "$1" --arg s "$2" '[.[] | select(.path == $p and (.body | contains($s)))] | length' "$hook" || echo 0; }
health_at_is() { [[ $(health_at "$1" "$2") == "$3" ]]; }
health_order() { jq -s -r --arg p "$1" '[.[] | select(.path == $p) | if (.body | contains("recovered")) then "recovered" else "alert" end] | join(" ")' "$hook"; }
health_order_is() { [[ $(health_order "$1") == "$2" || $(health_order "$1") == "recovered alert" ]]; }
health_restart() {
  kill "$health_worker" 2>/dev/null
  wait "$health_worker" 2>/dev/null
  "${health_env[@]}" "$vp" serve >>"$hs/worker.log" 2>&1 & health_worker=$!
  wait_until 5 grep -q 'watching 0 grant' "$hs/worker.log"
}
backup_alert='Scheduled backups needs attention'
backup_ok() { printf 'ok\t%s\n' "$(date +%s)" >"$hs/backup.status"; }
backup_stale() { printf 'ok\t1\n' >"$hs/backup.status"; }
backup_ok
hvp ask notify http://127.0.0.1:19796/n1 >/dev/null
sleep 2
touch "$hs/hook-fail"
backup_stale
wait_until 6 grep -q 'health alert: notifying the owner failed: HTTP 500' "$hs/worker.log"
rm "$hs/hook-fail"
wait_until 6 health_at_is /n1 "$backup_alert" 1
sleep 2
check "health: an alert the receiver refused is retried and delivered once while the condition lasts" "1" "$(health_at /n1 "$backup_alert")"
backup_ok
wait_until 6 health_at_is /n1 'Scheduled backups recovered' 1
hvp ask notify http://127.0.0.1:19796/n2 >/dev/null
sleep 2
touch "$hs/hook-slow"
backup_stale
sleep 2
backup_ok
wait_until 10 health_order_is /n2 'alert recovered'
rm "$hs/hook-slow"
check "health: a slow alert is delivered before the recovery that follows it" "alert recovered" "$(health_order /n2)"
hvp ask notify http://127.0.0.1:19796/n3 >/dev/null
sleep 2
backup_stale
wait_until 6 health_at_is /n3 "$backup_alert" 1
hvp ask notify http://127.0.0.1:19796/n4 >/dev/null
wait_until 6 health_at_is /n4 "$backup_alert" 1
sleep 2
check "health: a new channel hears the condition that is still failing, once" "1 1" "$(health_at /n3 "$backup_alert") $(health_at /n4 "$backup_alert")"
health_restart
sleep 3
check "health: a restart does not repeat an alert the owner already has" "1" "$(health_at /n4 "$backup_alert")"
kill "$health_worker" 2>/dev/null
wait "$health_worker" 2>/dev/null
backup_ok
health_restart
wait_until 6 health_at_is /n4 'Scheduled backups recovered' 1
check "health: a condition that cleared while the broker was down still sends its recovery" "1" "$(health_at /n4 'Scheduled backups recovered')"
kill "$health_worker" "$health_proxy" "$health_hook" 2>/dev/null
wait "$health_worker" "$health_proxy" "$health_hook" 2>/dev/null
rm -rf "$hs"
trap - EXIT
