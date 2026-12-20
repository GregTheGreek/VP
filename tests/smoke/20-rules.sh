direct() {
  local out
  for _ in 1 2 3 4; do
    out=$(curl -s --cacert .state/ca/ca.crt -x "http://vp:$(tr -d '\n' <.state/machine-token)@127.0.0.1:8080" \
      -H "Authorization: Bearer $1" -w '\n%{http_code}' "$2")
    [[ ${out##*$'\n'} == 429 ]] || break
    sleep 3
  done
  local said; said=$(jq -r '.error // (.received.Authorization | values | @base64d | @base64d)' <<<"${out%$'\n'*}" 2>/dev/null)
  echo "${out##*$'\n'} ${said//$real_openai/REAL}"
}
check "F3: a rule path must start with /" "1" "$($vp grant mock-openai-key --machine local --host httpbin.org --path 'v1/*' 2>&1 | grep -c 'paths start with /')"
rv=$($vp grant mock-openai-key --machine local --host httpbin.org --path '/anything/rv/*' 2>/dev/null | cut -d= -f2)
bad=$($vp grant mock-openai-key --machine local --host httpbin.org --path '/anything/bad/*' --var BADVAR 2>/dev/null | cut -d= -f2)
sed -i "s/\tBADVAR\t/\tBAD$(printf '\x7f')VAR\t/" .state/grants.tsv
$vp revoke "$rv" >/dev/null 2>&1
check "F3: a DEL in a saved row still renders, and the revoke is live" "403 credential_revoked" "$(direct "$rv" https://httpbin.org/anything/rv/x)"
rv=$($vp grant mock-openai-key --machine local --host httpbin.org --path '/anything/rv/*' 2>/dev/null | cut -d= -f2)
sed -i "s|\t/anything/bad/\*\t|\tanything-bad\t|" .state/grants.tsv
out=$($vp revoke "$rv" 2>&1)
check "F3: a config the proxy refuses says every grant is paused, and not that the change isn't live" "1 0" \
  "$(grep -c 'every grant is paused' <<<"$out") $(grep -c 'NOT live' <<<"$out")"
check "F3: the revoke is live anyway, and other placeholders are paused, not swapped" "403 credential_revoked|403 credential_paused" \
  "$(direct "$rv" https://httpbin.org/anything/rv/x)|$(direct ph_fixture_openai_7f3a9c4e8b21d605 $url)"
$vp revoke "$bad" >/dev/null 2>&1
sed -i "/\tBAD$(printf '\x7f')VAR\t/d" .state/grants.tsv
check "F3: revoking the bad grant brings the others back" "200 Bearer REAL" "$(direct ph_fixture_openai_7f3a9c4e8b21d605 $url)"
mv .state/vault/mock-openai-key .state/vault/mock-openai-key.away
$vp apply >/dev/null 2>&1
down=$(direct ph_fixture_openai_7f3a9c4e8b21d605 $url)
mv .state/vault/mock-openai-key.away .state/vault/mock-openai-key
$vp apply >/dev/null 2>&1
check "F4: store unavailable: refused loudly, the placeholder never sent upstream" "503 credential_store_unavailable" "$down"
check "F4: and swaps again once the store is back" "200 Bearer REAL" "$(direct ph_fixture_openai_7f3a9c4e8b21d605 $url)"

check "ports: a grant naming no port swaps over HTTPS on 443" "200 Bearer REAL|200 Bearer REAL" \
  "$(direct ph_fixture_openai_7f3a9c4e8b21d605 $url)|$(direct ph_fixture_openai_7f3a9c4e8b21d605 https://httpbin.org:443/anything/openai/v1)"
check "ports: never over plain HTTP, on port 80 or 443" "403 credential_outside_rules|403 credential_outside_rules" \
  "$(direct ph_fixture_openai_7f3a9c4e8b21d605 http://httpbin.org/anything/openai/v1)|$(curl -s --proxytunnel -x "http://vp:$(tr -d '\n' <.state/machine-token)@127.0.0.1:8080" \
      -H 'Authorization: Bearer ph_fixture_openai_7f3a9c4e8b21d605' -w '\n%{http_code}' http://httpbin.org:443/anything/openai/v1 | { o=$(cat); echo "${o##*$'\n'} $(jq -r .error <<<"${o%$'\n'*}")"; })"
check "ports: and is refused on another port of the same host" "403 credential_outside_rules" \
  "$(direct ph_fixture_openai_7f3a9c4e8b21d605 https://httpbin.org:8443/anything/openai/v1)"
check "ports: a Host header naming another port than the tunnel's is refused before any grant is read" "400 connect_authority_mismatch" \
  "$(curl -s -o /dev/null --cacert .state/ca/ca.crt -x "http://vp:$(tr -d '\n' <.state/machine-token)@127.0.0.1:8080" -H 'Host: httpbin.org:8443' \
      -H 'Authorization: Bearer ph_fixture_openai_7f3a9c4e8b21d605' -w '%{http_code}' $url) $(sleep 1; grep '"host":"httpbin.org:8443"' .state/audit.log | tail -1 | jq -r '.request_transforms[]? | select(.name == "request_validation") | .annotations.reason' 2>/dev/null)"
ph=$($vp grant mock-openai-key --machine local --host httpbin.org:443 --path '/anything/port/*' 2>/dev/null | cut -d= -f2)
check "ports: --host host:443 swaps on HTTPS only" "200 Bearer REAL|403 credential_outside_rules" \
  "$(direct "$ph" https://httpbin.org/anything/port/x)|$(direct "$ph" http://httpbin.org/anything/port/x)"
check "ports: the denial names the grant's host and port" "1" "$(curl -s -x "http://vp:$(tr -d '\n' <.state/machine-token)@127.0.0.1:8080" \
  -H "Authorization: Bearer $ph" http://httpbin.org/anything/port/x | jq -r .message | grep -c 'at httpbin.org:443')"
$vp revoke "$ph" >/dev/null
ph=$($vp grant mock-openai-key --machine local --host http://httpbin.org --path '/anything/plain/*' 2>/dev/null | cut -d= -f2)
check "ports: --host http://host opts into plain HTTP on 80, and only that" "200 Bearer REAL|403 credential_outside_rules" \
  "$(direct "$ph" http://httpbin.org/anything/plain/x)|$(direct "$ph" https://httpbin.org/anything/plain/x)"
$vp revoke "$ph" >/dev/null
check "ports: a bad port or host is refused" "6" "$(for h in httpbin.org:0 httpbin.org:99999 httpbin.org:x 'httpbin .org' httpbin.org:+1 httpbin.org.:443; do
    $vp grant mock-openai-key --machine local --host "$h" 2>&1 | grep -c 'invalid host'; done | awk '{n += $1} END {print n}')"
check "ports: vp allow takes no port" "1" "$($vp allow example.org:8443 2>&1 | grep -c 'without a port')"
check "header: names that aren't HTTP tokens (the grant could never swap) are refused" "1 1 1" \
  "$(for h in ':' 'X Y' 'X-Key:'; do $vp grant mock-openai-key --machine local --host httpbin.org --header "$h" 2>&1 | grep -c 'invalid header'; done | paste -sd' ')"
ph=$($vp grant mock-openai-key --machine local --host httpbin.org --path '/anything/m*' 2>/dev/null | cut -d= -f2)
check "paths: * stays within one segment: /anything/m* swaps on /anything/m0, never /anything/m/ or /anything/m0/x" \
  "200 Bearer REAL|403 credential_outside_rules|403 credential_outside_rules" \
  "$(direct "$ph" https://httpbin.org/anything/m0)|$(direct "$ph" https://httpbin.org/anything/m/)|$(direct "$ph" https://httpbin.org/anything/m0/x)"
$vp revoke "$ph" >/dev/null
ph=$($vp grant mock-openai-key --machine local --host httpbin.org --path '/anything/*/sub/*' 2>/dev/null | cut -d= -f2)
check "paths: a glob before /* matches one segment, then anything below" \
  "200 Bearer REAL|200 Bearer REAL|403 credential_outside_rules|403 credential_outside_rules|403 credential_outside_rules" \
  "$(direct "$ph" https://httpbin.org/anything/a/sub)|$(direct "$ph" https://httpbin.org/anything/a/sub/x/y)|$(direct "$ph" https://httpbin.org/anything/a/b/sub/x)|$(direct "$ph" https://httpbin.org/anything/a/subx)|$(direct "$ph" https://httpbin.org/anything//sub/x)"
check "paths: vp list says /* in plain words" "1" "$($vp list --mine 2>/dev/null | grep -c '  never  .* on /anything/\*/sub and below$')"
$vp revoke "$ph" >/dev/null
check "paths: a backslash or ; in the path never matches" "403 credential_outside_rules|403 credential_outside_rules|403 credential_outside_rules|403 credential_outside_rules" \
  "$(direct ph_fixture_openai_7f3a9c4e8b21d605 'https://httpbin.org/anything/openai/v1%5Cx')|$(direct ph_fixture_openai_7f3a9c4e8b21d605 'https://httpbin.org/anything/openai/v1%5cadmin')|$(direct ph_fixture_openai_7f3a9c4e8b21d605 'https://httpbin.org/anything/openai/v1;x')|$(direct ph_fixture_openai_7f3a9c4e8b21d605 'https://httpbin.org/anything/openai/v1%3Bx')"
ph=$($vp grant mock-openai-key --machine local --host httpbin.org --path '/anything/a/b' 2>/dev/null | cut -d= -f2)
check "paths: an encoded / is part of its segment, as upstream reads it: /anything/a/b never swaps on a%2Fb, nor openai/* on openai%2Fx" \
  "200 Bearer REAL|403 credential_outside_rules|403 credential_outside_rules|403 credential_outside_rules" \
  "$(direct "$ph" https://httpbin.org/anything/a/b)|$(direct "$ph" https://httpbin.org/anything/a%2Fb)|$(direct "$ph" https://httpbin.org/anything/a%2fb)|$(direct ph_fixture_openai_7f3a9c4e8b21d605 https://httpbin.org/anything/openai%2Fx)"
$vp revoke "$ph" >/dev/null
ph=$($vp grant mock-openai-key --machine local --host httpbin.org --path '/anything/gl/*' 2>/dev/null | cut -d= -f2)
check "paths: an encoded / below a /* base still swaps, since that segment is under the base either way" "200 Bearer REAL|403 credential_outside_rules" \
  "$(direct "$ph" https://httpbin.org/anything/gl/group%2Fproj/issues)|$(direct "$ph" https://httpbin.org/anything/gl%2Fx)"
$vp revoke "$ph" >/dev/null
ph=$($vp grant mock-anthropic-key --machine local --provider anthropic --host httpbin.org --header Authorization 2>/dev/null | cut -d= -f2)
check "presets: anthropic lets Claude Code read its settings and policy limits, and nothing else under /api" \
  "404|404|403 credential_outside_rules|403 credential_outside_rules|403 credential_outside_rules" \
  "$(for p in claude_code/settings claude_code/policy_limits claude_code/organizations/metrics_enabled claude_cli/bootstrap event_logging/v2/batch; do
      direct "$ph" "https://httpbin.org/api/$p" | sed 's/ $//'; done | paste -sd'|')"
check "presets: Claude Code's settings path is GET only" "403" \
  "$(curl -s -o /dev/null -w '%{http_code}' --cacert .state/ca/ca.crt -x "http://vp:$(tr -d '\n' <.state/machine-token)@127.0.0.1:8080" \
    -X POST -H "Authorization: Bearer $ph" https://httpbin.org/api/claude_code/settings)"
$vp revoke "$ph" >/dev/null

check "vp allow: wildcard hosts rejected" "3 rejected" "$(
  r=0; for h in '*' '*.npmjs.org' 'registry.npmjs.*'; do
    [[ $($vp allow "$h" 2>&1) == *'wildcards are not allowed'* ]] && r=$((r+1)); done; echo "$r rejected")"
$vp allow postman-echo.com >/dev/null
check "vp allow: the host is reachable" "200" "$(connect_status $echo_url)"
check "vp allow: a placeholder sent there is refused, never swapped" "403 credential_outside_rules" "$(denial $echo_url ph_fixture_openai_7f3a9c4e8b21d605)"
check "vp allow list: built-in registries and added hosts" "pypi.org	built-in registry|postman-echo.com	vp allow" \
  "$($vp allow list | grep -x -e 'pypi.org	built-in registry' -e 'postman-echo.com	vp allow' | paste -sd'|')"
$vp allow rm postman-echo.com >/dev/null
check "vp allow rm: the host is blocked again" "403" "$(connect_status $echo_url)"
oob=$($vp grant mock-openai-key --machine local --var SMOKE_OOB --host httpbin.org --path '/anything/oob/*' 2>/dev/null | cut -d= -f2)
sleep 3
sed -i 's|\t/anything/oob/\*\t|\toob\t|' .state/grants.tsv
$vp apply >/dev/null 2>&1
check "paused fallback: an invalid saved rule pauses the other placeholders" "403 credential_paused" "$(direct ph_fixture_openai_7f3a9c4e8b21d605 $url)"
sed -i 's|\toob\t|\t/anything/oob/*\t|' .state/grants.tsv
openai_live() { [[ $(direct ph_fixture_openai_7f3a9c4e8b21d605 $url) == "200 Bearer REAL" ]]; }
wait_until 20 openai_live
check "paused fallback: repairing the saved rule restores the full config with no vp command" "200 Bearer REAL" "$(direct ph_fixture_openai_7f3a9c4e8b21d605 $url)"
$vp revoke "$oob" >/dev/null
