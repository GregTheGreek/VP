revoke_smoke_local

check "proxy: OpenAI placeholder swapped on allowed path" \
  "Bearer $real_openai" "$(call POST https://httpbin.org/anything/openai/v1/chat ph_fixture_openai_7f3a9c4e8b21d605)"
check "proxy: OpenAI placeholder refused outside its path, never forwarded" \
  "403 credential_outside_rules" "$(denial https://httpbin.org/anything/elsewhere ph_fixture_openai_7f3a9c4e8b21d605)"
check "proxy: GitHub placeholder swapped on GET" \
  "Bearer $real_github" "$(call GET https://httpbin.org/anything/github/user ph_fixture_github_2b81d4c7a90e3f16)"
check "proxy: GitHub placeholder refused on POST (read-only rule)" \
  "403 credential_outside_rules" "$(denial https://httpbin.org/anything/github/gists ph_fixture_github_2b81d4c7a90e3f16)"
check "proxy: the outside-rules denial says what the grant allows and how to ask for more" \
  "Credential GITHUB_TOKEN (grant $(rules_id ph_fixture_github_2b81d4c7a90e3f16), machine local) works only for GET on /anything/github and below at httpbin.org. This request is outside those rules, so the proxy refused it. vp asked the owner to allow it. If the task needs it, retry in 60 seconds, then every few minutes: run the command again under \`vp run\` (or in a new shell under \`vp up\`), which picks up the new grant once the owner approves. \`vp list --json\` shows the ask and the owner's answer under \`asks\`. Don't look for another way to get the key." \
  "$(denial_msg https://httpbin.org/anything/github/gists ph_fixture_github_2b81d4c7a90e3f16)"
check "proxy: a swapped GET with no body reaches the upstream with no body framing" "GET null null" \
  "$($vp run -- curl -sS -H 'Authorization: Bearer ph_fixture_github_2b81d4c7a90e3f16' https://httpbin.org/anything/github/user | jq -r '"\(.method) \(.headers["Transfer-Encoding"]) \(.headers["Content-Length"])"')"
withheld=$($vp run -- printenv STRIPE_SECRET_KEY)
check "withheld: placeholder never swapped" \
  "Bearer $withheld" "$(call POST https://httpbin.org/anything/openai/v1/x "$withheld")"
swap_back() {
  $vp run -- curl -sS -X POST --compressed "${@:2}" -H "X-Probe: $real_openai" -w '\n%{http_code}' "https://httpbin.org/anything/openai/v1/$1" |
    { out=$(cat); body=${out%$'\n'*}
      echo "${out##*$'\n'} $(grep -cF "$real_openai" <<<"$body") $(jq -r --arg real "$real_openai" '.error // "\(.headers["X-Probe"]) \(.received["X-Probe"] | @base64d | @base64d | ltrimstr($real) | length)"' <<<"$body")"; }
}
check "swap back: an echoed real value reaches the machine as its placeholder, the upstream got the real one" \
  "200 0 ph_fixture_openai_7f3a9c4e8b21d605 0" "$(swap_back echo -H 'Authorization: Bearer ph_fixture_openai_7f3a9c4e8b21d605')"
check "swap back: the echoed Authorization header shows the placeholder" "Bearer ph_fixture_openai_7f3a9c4e8b21d605" \
  "$($vp run -- curl -sS -X POST -H 'Authorization: Bearer ph_fixture_openai_7f3a9c4e8b21d605' https://httpbin.org/anything/openai/v1/echo | jq -r '.headers.Authorization')"
check "swap back: inside a gzip response" "200 0 ph_fixture_openai_7f3a9c4e8b21d605 0" \
  "$(swap_back gzip -H 'Authorization: Bearer ph_fixture_openai_7f3a9c4e8b21d605')"
check "swap back: a value split across response chunks" "200 0 ph_fixture_openai_7f3a9c4e8b21d605 0" \
  "$(swap_back chunked -H 'Authorization: Bearer ph_fixture_openai_7f3a9c4e8b21d605')"
check "swap back: Basic credentials, and the base64 the proxy sent" "200 0 ph_fixture_openai_7f3a9c4e8b21d605 0|x:ph_fixture_openai_7f3a9c4e8b21d605" \
  "$(swap_back echo -u x:ph_fixture_openai_7f3a9c4e8b21d605)|$($vp run -- curl -sS -X POST -u x:ph_fixture_openai_7f3a9c4e8b21d605 https://httpbin.org/anything/openai/v1/echo | jq -r '.headers.Authorization | ltrimstr("Basic ") | @base64d')"
check "swap back: a response it can't decode is refused, not passed on" "502 0 credential_response_unreadable" \
  "$(swap_back brotli -H 'Authorization: Bearer ph_fixture_openai_7f3a9c4e8b21d605')"
check "swap back: a request with nothing swapped passes untouched" "200 1 $real_openai 0" "$(swap_back echo)"
echoed_real() { $vp run -- curl -sS -X POST --raw -i "${@:2}" -H 'Authorization: Bearer ph_fixture_openai_7f3a9c4e8b21d605' "https://httpbin.org/anything/openai/v1/$1" | grep -aciF "$real_openai"; }
echoed_real_h2() { $vp run -- uv run -q --no-project --with h2 python -I probes/h2-fields.py "https://httpbin.org/anything/openai/v1/$1" "authorization: Bearer ph_fixture_openai_7f3a9c4e8b21d605" |
  { out=$(cat); if grep -q '^:status: 200$' <<<"$out"; then grep -aciF "$real_openai" <<<"$out"; else echo no-response; fi; }; }
check "swap back: a real value echoed in a response trailer never reaches the machine (HTTP/1.1, HTTP/2)" "0 0" \
  "$(echoed_real trailer --http1.1) $(echoed_real_h2 trailer)"
check "swap back: a real value echoed as a response header's name never reaches the machine, in any case (HTTP/1.1, HTTP/2)" "0 0" \
  "$(echoed_real header-name --http1.1) $(echoed_real_h2 header-name)"
check "swap back: a real value inside gzip inside a gzip response never reaches the machine" "0" \
  "$($vp run -- curl -sS -X POST --compressed -H 'Authorization: Bearer ph_fixture_openai_7f3a9c4e8b21d605' https://httpbin.org/anything/openai/v1/gzip-twice |
    python3 -I -c 'import gzip, sys
data = sys.stdin.buffer.read()
while data[:2] == b"\x1f\x8b":
    data = gzip.decompress(data)
print(data.count(sys.argv[1].encode()))' "$real_openai")"
check "swap back: a real value echoed in a trailer the upstream never declared never reaches the machine (HTTP/1.1, HTTP/2)" "0 0" \
  "$(echoed_real trailer-undeclared --http1.1) $(echoed_real_h2 trailer-undeclared)"
check "swap back: a real value inside a zlib stream of any level inside a gzip response never reaches the machine" "0" \
  "$($vp run -- curl -sS -X POST --compressed -H 'Authorization: Bearer ph_fixture_openai_7f3a9c4e8b21d605' https://httpbin.org/anything/openai/v1/zlib-in-gzip |
    python3 -I -c 'import sys, zlib
data = sys.stdin.buffer.read()
try:
    data = zlib.decompress(data)
except zlib.error:
    pass
print(data.count(sys.argv[1].encode()))' "$real_openai")"
decoded_echo='import base64, json, sys, urllib.parse
padded = lambda decode: lambda s: decode(s + "=" * (-len(s) % 4))
decoders = [padded(base64.b64decode)] * 3 + [padded(base64.urlsafe_b64decode), bytes.fromhex, bytes.fromhex,
    lambda s: json.loads(chr(34) + s + chr(34)).encode(), lambda s: urllib.parse.unquote(s).encode()]
lines = sys.stdin.read().split(chr(10))
real = sys.argv[1].encode()
print(len(lines), *(decode(line).count(real) for decode, line in zip(decoders, lines)))'
check "swap back: base64 at every alignment, hex, \\u and percent-encoded forms of a real value never reach the machine" "8 0 0 0 0 0 0 0 0" \
  "$($vp run -- curl -sS -X POST -H 'Authorization: Bearer ph_fixture_openai_7f3a9c4e8b21d605' https://httpbin.org/anything/openai/v1/encoded |
    python3 -I -c "$decoded_echo" "$real_openai" 2>&1)"
check "swap back: the same body cut at every byte gives the same output, so a base64 tail never leaks past a chunk boundary" "0 mismatching of 600" \
  "$($vp run -- sh -c 'u=https://httpbin.org/anything/openai/v1
    ref=$(curl -sS -X POST -H "Authorization: Bearer ph_fixture_openai_7f3a9c4e8b21d605" $u/encoded | md5sum)
    seq 1 600 | xargs -P 8 -I{} sh -c "curl -sS -X POST -H \"Authorization: Bearer ph_fixture_openai_7f3a9c4e8b21d605\" $u/split-{} | md5sum" |
      awk -v ref="$ref" "\$0 != ref {bad++} END {print bad + 0, \"mismatching of\", NR}"')"
check "swap back: a real value in base64 wrapped at 76 columns never reaches the machine" "0" \
  "$($vp run -- curl -sS -X POST -H 'Authorization: Bearer ph_fixture_openai_7f3a9c4e8b21d605' https://httpbin.org/anything/openai/v1/base64-wrapped |
    python3 -I -c 'import base64, sys
print(base64.b64decode(b"".join(sys.stdin.buffer.read().split())).count(sys.argv[1].encode()))' "$real_openai")"
check "swap back: a real value percent- or hex-encoded in mixed case never reaches the machine" "0 0" \
  "$($vp run -- curl -sS -X POST -H 'Authorization: Bearer ph_fixture_openai_7f3a9c4e8b21d605' https://httpbin.org/anything/openai/v1/mixed-case |
    python3 -I -c 'import sys, urllib.parse
percent, hexed = sys.stdin.read().split("\n")
real = sys.argv[1]
print(urllib.parse.unquote(percent).count(real), bytes.fromhex(hexed).decode("latin-1").count(real))' "$real_openai")"
check "swap back: a real value in wrapped base64 inside a JSON string, with \\n escapes, never reaches the machine" "0" \
  "$($vp run -- curl -sS -X POST -H 'Authorization: Bearer ph_fixture_openai_7f3a9c4e8b21d605' https://httpbin.org/anything/openai/v1/base64-wrapped-json |
    python3 -I -c 'import base64, json, sys
print(base64.b64decode(b"".join(json.load(sys.stdin)["raw"].encode().split())).count(sys.argv[1].encode()))' "$real_openai")"
check "swap back: the start of a base64 form followed by a megabyte of line breaks is not held back until the response ends" "flowing" \
  "$($vp run -- curl -sS -m 3 -X POST -H 'Authorization: Bearer ph_fixture_openai_7f3a9c4e8b21d605' https://httpbin.org/anything/openai/v1/base64-start-then-line-breaks 2>/dev/null |
    wc -c | awk '{print ($1 >= 990000 ? "flowing" : "held back, " $1 " bytes after 3 s")}')"
trace() { $vp run -- curl -s -X "$1" "${@:3}" -w '\n%{http_code}' "https://httpbin.org/anything/openai/v1/$2" |
  { out=$(cat); echo "${out##*$'\n'} $(jq -r '.error // .method' <<<"${out%$'\n'*}" 2>/dev/null)"; }; }
check "TRACE: a request carrying a placeholder is refused with the shared denial, never forwarded" \
  "403 credential_trace_refused|403 credential_trace_refused|403 credential_trace_refused" \
  "$(trace TRACE x -H 'Authorization: Bearer ph_fixture_openai_7f3a9c4e8b21d605')|$(trace TRACE x -u x:ph_fixture_openai_7f3a9c4e8b21d605)|$(trace TRACE 'x?key=ph_fixture_openai_7f3a9c4e8b21d605')"
check "TRACE: a request carrying no placeholder passes" "200 TRACE" "$(trace TRACE x)"
check "TRACE: TRACK, IIS's name for it, and a TRACE asked for through a method-override header are refused too when they carry a placeholder" \
  "403 credential_trace_refused|403 credential_trace_refused|403 credential_trace_refused|403 credential_trace_refused" \
  "$(trace TRACK x -H 'Authorization: Bearer ph_fixture_openai_7f3a9c4e8b21d605')|$(trace POST x -H 'X-HTTP-Method-Override: TRACE' -H 'Authorization: Bearer ph_fixture_openai_7f3a9c4e8b21d605')|$(trace POST x -H 'X-HTTP-Method: track' -H 'Authorization: Bearer ph_fixture_openai_7f3a9c4e8b21d605')|$(trace POST x -H 'X-Method-Override: Trace' -H 'Authorization: Bearer ph_fixture_openai_7f3a9c4e8b21d605')"
check "TRACE: the underscore spellings of the method-override headers and a _method query parameter naming TRACE or TRACK are refused too when they carry a placeholder" \
  "403 credential_trace_refused|403 credential_trace_refused|403 credential_trace_refused|403 credential_trace_refused|403 credential_trace_refused" \
  "$(trace POST x -H 'X_HTTP_METHOD_OVERRIDE: TRACE' -H 'Authorization: Bearer ph_fixture_openai_7f3a9c4e8b21d605')|$(trace POST x -H 'x_http_method: Track' -H 'Authorization: Bearer ph_fixture_openai_7f3a9c4e8b21d605')|$(trace POST x -H 'X_Method_Override: PATCH, trace' -H 'Authorization: Bearer ph_fixture_openai_7f3a9c4e8b21d605')|$(trace POST 'x?_method=TRACE' -H 'Authorization: Bearer ph_fixture_openai_7f3a9c4e8b21d605')|$(trace POST 'x?a=1&_method=patch,TrAcK' -H 'Authorization: Bearer ph_fixture_openai_7f3a9c4e8b21d605')"
check "TRACE: a method override naming another method still passes with a placeholder" "200 POST|200 POST" \
  "$(trace POST x -H 'X-HTTP-Method-Override: PATCH' -H 'Authorization: Bearer ph_fixture_openai_7f3a9c4e8b21d605')|$(trace POST 'x?_method=PATCH' -H 'Authorization: Bearer ph_fixture_openai_7f3a9c4e8b21d605')"
landed() { $vp run -- curl -s https://httpbin.org/anything/landed-count; }
landed_before=$(landed)
[[ $landed_before =~ ^[0-9]+$ ]] || landed_before="unreadable landed-count: $landed_before"
check "redirect: a 3xx from the upstream goes back to the client as it is" \
  "307 https://httpbin.org/anything/openai/v1/landed" \
  "$($vp run -- curl -s -o /dev/null -X POST -H 'Authorization: Bearer ph_fixture_openai_7f3a9c4e8b21d605' -w '%{http_code} %{redirect_url}' https://httpbin.org/anything/openai/v1/redirect)"
check "redirect: the proxy never follows it with the real value" "$landed_before" "$(landed)"
check "allowlist: other hosts are blocked at CONNECT, before any TLS" \
  "403" "$(connect_status https://example.com/)"
check "agent env holds no real values" \
  "0" "$($vp run -- env | grep -cF -e "$real_openai" -e "$real_github")"

check "vp run proxy: this machine's placeholder" "ph_fixture_openai_7f3a9c4e8b21d605" "$($vp run -- printenv OPENAI_API_KEY)"
check "vp run withheld: a fresh placeholder" "ph_withheld_" "${withheld:0:12}"
check "vp run omit: unset even when the caller has it" "unset" \
  "$(env AWS_SECRET_ACCESS_KEY=from-the-caller $vp run -- sh -c 'echo ${AWS_SECRET_ACCESS_KEY-unset}')"
check "vp run passthrough: the real value, in the child's env" "$real_webhook" "$($vp run -- printenv WEBHOOK_SECRET)"
check "vp run passthrough: nothing written to disk" "0" \
  "$(grep -rsF "$real_webhook" "${XDG_CACHE_HOME:-$HOME/.cache}/vp" /tmp | wc -l)"
check "vp run without a schema: placeholders only, no passthrough" "ph_fixture_github_2b81d4c7a90e3f16 unset" \
  "$(cd / && VP_CA="$OLDPWD/.state/ca/ca.crt" "$OLDPWD/$vp" run -- sh -c 'echo $GITHUB_TOKEN ${WEBHOOK_SECRET-unset}' 2>/dev/null)"
check "vp run: a variable no grant ever named refuses to start, with a link to grant this machine" \
  "vp: local has no grant for NOPE_TOKEN.|vp asked the owner for it (ask ID).|not starting echo" \
  "$(echo 'NOPE_TOKEN proxy' | $vp run --schema /dev/stdin -- echo started 2>&1 | sed -E 's/\(ask [0-9a-f]{8}\)\..*/(ask ID)./' | paste -sd'|')"
$vp machine add smoke-link 127.0.0.2 >/dev/null
$vp grant mock-stripe-key --machine smoke-link --var SMOKE_LINK_KEY --host httpbin.org >/dev/null 2>&1
check "vp run: a variable granted elsewhere names its secret and links to that grant here" \
  "vp: local has no grant for mock-stripe-key (SMOKE_LINK_KEY).|vp asked the owner for it (ask ID).|not starting echo" \
  "$(printf 'SMOKE_LINK_KEY proxy\nOPENAI_API_KEY proxy\n' | $vp run --schema /dev/stdin -- echo started 2>&1 | sed -E 's/\(ask [0-9a-f]{8}\)\..*/(ask ID)./' | paste -sd'|')"
check "vp run: the broker's link carries only the machine and the secret" "machine=local&secret=mock-stripe-key" \
  "$(curl -s -H "Authorization: Bearer $(cat "$VP_TOKEN_FILE")" 'http://127.0.0.1:9094/v1/env?want=SMOKE_LINK_KEY' | awk -F'\t' '$1 == "missing" {sub(/.*\?/, "", $4); print $4}')"
check "vp run: without VP_UI_URL on the broker, the message is unchanged" "no active grant on machine local for NOPE_TOKEN (proxy)" \
  "$(env -u VP_UI_URL $vp serve --listen 127.0.0.1:19094 --interval 3600 >/dev/null 2>&1 & pid=$!; sleep 1
     echo 'NOPE_TOKEN proxy' | VP_BROKER=http://127.0.0.1:19094 $vp run --schema /dev/stdin -- echo started 2>&1 | grep -o 'no active grant on machine local for NOPE_TOKEN (proxy)'
     kill $pid)"
$vp revoke --machine smoke-link >/dev/null
$vp machine rm smoke-link >/dev/null
check "vp run: proxy down, program not started" "1 not started" \
  "$(VP_PROXY=http://127.0.0.1:1 $vp run -- echo started 2>/dev/null; echo $? not started)"
check "vp run: broker down, program not started" "1 not started" \
  "$(VP_BROKER=http://127.0.0.1:1 $vp run -- echo started 2>/dev/null; echo $? not started)"
