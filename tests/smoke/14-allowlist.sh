echo_auth() { $vp run -- curl -s -X POST -H "Authorization: Bearer $1" $echo_url | jq -r '(.received.Authorization | values | @base64d | @base64d)'; }
$vp prune --older-than 1s >/dev/null
check "allowlist: a host with no grant is blocked" "403" "$(connect_status $echo_url)"
ph=$($vp grant mock-openai-key --machine local --host postman-echo.com 2>/dev/null | cut -d= -f2)
id_host=$($vp audit --grant "$ph" 2>/dev/null | awk -F'\t' 'NR == 2 {print $2}')
check "allowlist: vp grant opens its host" "Bearer $real_openai" "$(echo_auth "$ph")"
$vp revoke "$ph" >/dev/null
check "allowlist: a revoked grant's host stays open for its loud denial" "403 credential_revoked" "$(denial $echo_url "$ph")"

sleep 2
$vp prune --older-than 1s >/dev/null
check "vp prune: grant removed from the store" "0" "$($vp list | grep -c "^$id_host")"
check "vp prune: placeholder removed from the proxy config" "0" "$(grep -c "$ph" .state/iron-proxy.yaml)"
check "vp prune: its host is blocked again" "403" "$(connect_status $echo_url)"
check "vp prune: fixture grants untouched" "Bearer $real_openai" "$(call POST $url ph_fixture_openai_7f3a9c4e8b21d605)"
check "vp audit: a pruned grant keeps its timeline" \
  "issued@local swapped@local revoked@local rejected:revoked@local" "$(timeline "$id_host")"

$vp secret add smoke-rm file:.state/vault/mock-openai-key >/dev/null
ph=$($vp grant smoke-rm --machine local --host httpbin.org --path '/anything/openai/*' 2>/dev/null | cut -d= -f2)
$vp grant smoke-rm --machine local --var SMOKE_RM_TOKEN --mode passthrough >/dev/null 2>&1
check "vp secret rm: grant swapped before" "Bearer $real_openai" "$(call POST $url "$ph")"
check "vp secret rm: revokes its active grants" "secret smoke-rm removed; revoked 2 active grant(s)" "$($vp secret rm smoke-rm 2>&1)"
check "vp secret rm: secret gone, grants revoked" "0 revoked,revoked" \
  "$($vp secret list | grep -c '^smoke-rm') $($vp list | awk -F'\t' '$3 == "smoke-rm" {print $NF}' | paste -sd,)"
check "vp secret rm: placeholder fails loudly" "403 credential_revoked" "$(denial $url "$ph")"
check "vp secret rm: passthrough no longer released" "vp: local has no grant for SMOKE_RM_TOKEN." \
  "$(echo 'SMOKE_RM_TOKEN passthrough' | $vp run --schema /dev/stdin -- echo started 2>&1 | head -1)"
check "vp secret rm: revocations in the audit timeline" "issued@local swapped@local revoked@local" \
  "$(timeline "$ph" | cut -d' ' -f1-3)"
check "vp secret rm: unknown secret is an error" "vp: unknown secret smoke-rm" "$($vp secret rm smoke-rm 2>&1)"
printf 'sk-smoke-newline-%s\n' "$(openssl rand -hex 8)" >.state/vault/smoke-newline && chmod 600 .state/vault/smoke-newline
$vp secret add smoke-newline file:.state/vault/smoke-newline >/dev/null
ph=$($vp grant smoke-newline --machine local --host httpbin.org --path '/anything/openai/*' 2>/dev/null | cut -d= -f2)
check "file: secret saved with echo: the swap sends the key without its trailing newline" "Bearer $(head -1 .state/vault/smoke-newline)" "$(call POST $url "$ph")"
$vp secret rm smoke-newline >/dev/null; rm -f .state/vault/smoke-newline
for ending in crlf double-newline cr spaces; do
  case $ending in
    crlf) value=$'token\r\n'; want=token ;;
    double-newline) value=$'token\n\n'; want=$'token\n' ;;
    cr) value=$'token\r'; want=$'token\r' ;;
    spaces) value=' token '; want=' token ' ;;
  esac
  printf %s "$value" >".state/vault/smoke-$ending"
  chmod 600 ".state/vault/smoke-$ending"
  $vp secret add "smoke-$ending" "file:.state/vault/smoke-$ending" >/dev/null
  ph=$($vp grant "smoke-$ending" --machine local --host httpbin.org --path '/anything/openai/*' 2>/dev/null | cut -d= -f2)
  got=$($vp run -- curl -s -X POST -u "user:$ph" "$url" | jq -r '(.received.Authorization | values | @base64d | @base64d)')
  check "file: $ending preserves bytes except one trailing line break" "Basic $(printf 'user:%s' "$want" | base64 -w0)" "$got"
  $vp secret rm "smoke-$ending" >/dev/null
  rm -f ".state/vault/smoke-$ending"
done
host_blocked() { [[ $(connect_status "$1") == 403 ]]; }
$vp allow postman-echo.com >/dev/null
check "serve retry: an allowed host is reachable" "200" "$(connect_status $echo_url)"
sleep 3
out=$(VP_MGMT=127.0.0.1:1 $vp allow rm postman-echo.com 2>&1)
check "serve retry: allow rm with the proxy unreachable is saved, not live" "1" "$(grep -c 'NOT live' <<<"$out")"
wait_until 20 host_blocked $echo_url
check "serve retry: serve loads the saved allow rm with no other change" "403" "$(connect_status $echo_url)"
$vp allow rm postman-echo.com >/dev/null 2>&1

ud=$PWD/.state/upstream-deny
mkdir -p "$ud"
sed -e 's/127.0.0.1:8080/127.0.0.1:18085/' -e 's/127.0.0.1:18080/127.0.0.1:18086/' -e 's/127.0.0.1:18443/127.0.0.1:18446/' \
  -e 's/127.0.0.1:9090/127.0.0.1:19190/' -e 's/127.0.0.1:9092/127.0.0.1:19192/' \
  -e 's/{{HOSTS}}/["10.255.255.1", "100.100.100.100", "127.0.0.1"]/' -e 's/{{DENIED}}/[]/' -e 's/{{CLIENTS}}/[]/' \
  -e 's/{{GRANTS}}/[]/' -e 's/{{AWS_AUTH}}//' iron-proxy.base.yaml >"$ud/proxy.yaml"
python3 -I -m http.server -b 127.0.0.1 19197 -d "$ud" >/dev/null 2>&1 & ud_upstream=$!
wait_until 5 port_up 19197
start_broker_template_proxy() {
  env -u HTTPS_PROXY -u HTTP_PROXY -u IRON_PROXY_UPSTREAM_DENY_CIDRS IRON_MANAGEMENT_API_KEY=upstream-deny-smoke "$@" \
    .state/bin/iron-proxy -config "$ud/proxy.yaml" >"$ud/proxy.log" 2>&1 & ud_proxy=$!
  wait_until 10 port_up 18085
}
stop_broker_template_proxy() { kill "$ud_proxy" 2>/dev/null; wait "$ud_proxy" 2>/dev/null; }
via_broker_template() { curl -s -m 5 -o /dev/null -w '%{http_code}' -x http://127.0.0.1:18085 "$1"; }
start_broker_template_proxy
check "upstream deny: the broker template refuses an allowed host on RFC1918, tailnet or loopback" "502 502 502 3" \
  "$(via_broker_template http://10.255.255.1/) $(via_broker_template http://100.100.100.100/) $(via_broker_template http://127.0.0.1:19197/) $(grep -c 'denied by upstream_deny_cidrs' "$ud/proxy.log")"
stop_broker_template_proxy
start_broker_template_proxy IRON_PROXY_UPSTREAM_DENY_CIDRS=169.254.169.254/32,fd00:ec2::254/128,fd20:ce::254/128
check "upstream deny: IRON_PROXY_UPSTREAM_DENY_CIDRS in broker.env replaces the list, so an owner can open an internal host" "200" \
  "$(via_broker_template http://127.0.0.1:19197/)"
stop_broker_template_proxy
kill "$ud_upstream" 2>/dev/null; wait "$ud_upstream" 2>/dev/null
rm -rf "$ud"
