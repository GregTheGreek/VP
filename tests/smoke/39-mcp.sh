mcp_dir=$PWD/.state/mcp
mkdir -p "$mcp_dir"
mcp_pids=()
mcp_cleanup() {
  for p in "${mcp_pids[@]}"; do kill -- -"$p" 2>/dev/null; wait "$p" 2>/dev/null; done
  $vp revoke --machine smoke-mcp >/dev/null 2>&1
  $vp machine rm smoke-mcp >/dev/null 2>&1
}
for p in 19781 19788 19880 19881 19882 19990 19992 19994; do
  port_up "$p" && { echo "FAIL  mcp: fixture port $p already in use"; exit 2; }
done
trap mcp_cleanup EXIT
rm -rf "$mcp_dir"
mkdir -p "$mcp_dir"
npm ci --prefix ../kits/mcp --no-audit --no-fund >"$mcp_dir/npm.log" 2>&1 || exit 1
$vp machine add smoke-mcp any >/dev/null 2>&1
mcp_ph=$($vp grant mock-github-token --machine smoke-mcp --var MCP_TOKEN --host httpbin.org --method GET --method POST --path /mcp --path /sse --path '/messages*' 2>"$mcp_dir/grant.log" | sed -n '1s/^MCP_TOKEN=//p')
[[ $mcp_ph == ph_* ]] || exit 1
$vp machine token smoke-mcp --write "$mcp_dir/token" >/dev/null 2>&1 || exit 1
setsid python3 -I fakes/mcp-upstream.py 19781 .state/upstream/leaf.crt .state/upstream/leaf.key .state/vault/mock-github-token "$mcp_dir/ledger.jsonl" >"$mcp_dir/upstream.log" 2>&1 &
mcp_pids+=("$!")
HTTPS_PROXY=http://127.0.0.1:19781 HTTP_PROXY=http://127.0.0.1:19781 NO_PROXY=localhost,127.0.0.1 SSL_CERT_FILE=$PWD/.state/upstream/trust.pem \
  IRON_PROXY_UPSTREAM_DENY_CIDRS=169.254.169.254/32,fd00:ec2::254/128,fd20:ce::254/128 \
  IRON_MANAGEMENT_API_KEY=$(cat .state/mgmt-token) IRON_PROXY_TUNNEL_LISTEN=127.0.0.1:19880 \
  IRON_PROXY_HTTP_LISTEN=127.0.0.1:19881 IRON_PROXY_HTTPS_LISTEN=127.0.0.1:19882 \
  IRON_METRICS_LISTEN=127.0.0.1:19990 IRON_MANAGEMENT_LISTEN=127.0.0.1:19992 \
  setsid .state/bin/iron-proxy -config .state/iron-proxy.yaml >"$mcp_dir/proxy.log" 2>&1 &
mcp_pids+=("$!")
wait_until 15 port_up 19880 || exit 1
VP_MGMT=127.0.0.1:19992 setsid $vp serve --listen 127.0.0.1:19994 --interval 3600 >"$mcp_dir/broker.log" 2>&1 &
mcp_pids+=("$!")
wait_until 15 port_up 19994 || exit 1
mcp_run() { VP_BROKER=http://127.0.0.1:19994 VP_TOKEN_FILE="$mcp_dir/token" VP_PROXY=http://127.0.0.1:19880 $vp run --schema /dev/null -- "$@"; }
for mode in http sse; do
  MCP_TOKEN=$mcp_ph mcp_run node ../kits/mcp/check.js "$mode" >"$mcp_dir/$mode.json" 2>"$mcp_dir/$mode.err"
  mcp_out=$(cat "$mcp_dir/$mode.json")
  echo "      $mcp_out"
  check "mcp: $mode initializes, lists and calls a tool; 64 delayed progress events and split secrets restore before EOF" \
    "64 true" "$(jq -r '[.progress, .restored] | map(tostring) | join(" ")' <<<"$mcp_out" 2>/dev/null)"
done
check "mcp: upstream receives only the swapped dummy credential, never the placeholder" "true" \
  "$(jq -s 'length > 0 and all(.[]; .authorized)' "$mcp_dir/ledger.jsonl")"
check "mcp: removing vp's CA makes the same TLS endpoint fail verification" "untrusted" \
  "$(mcp_run env -u NODE_EXTRA_CA_CERTS -u SSL_CERT_FILE node --input-type=module -e '
    try { await fetch("https://httpbin.org/mcp"); process.exit(1); }
    catch (e) {
      if (!["SELF_SIGNED_CERT_IN_CHAIN", "UNABLE_TO_VERIFY_LEAF_SIGNATURE", "UNABLE_TO_GET_ISSUER_CERT_LOCALLY"].includes(e.cause?.code)) throw e;
      console.log("untrusted");
    }
  ' 2>"$mcp_dir/untrusted.err")"
mcp_before=$(wc -l <"$mcp_dir/ledger.jsonl")
check "mcp: placeholder outside its granted paths is refused" "403" \
  "$(mcp_run curl -s -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $mcp_ph" https://httpbin.org/outside)"
check "mcp: refused request never reaches upstream" "$mcp_before" "$(wc -l <"$mcp_dir/ledger.jsonl")"
check "mcp: dummy credential absent from client output and transport errors" "0" \
  "$(grep -lF "$real_github" "$mcp_dir/http.json" "$mcp_dir/sse.json" "$mcp_dir/http.err" "$mcp_dir/sse.err" | wc -l)"
setsid env EXECUTOR_DATA_DIR="$mcp_dir/executor" EXECUTOR_NO_UPDATE_CHECK=1 VP_BROKER=http://127.0.0.1:19994 VP_TOKEN_FILE="$mcp_dir/token" VP_PROXY=http://127.0.0.1:19880 \
  $vp run --schema /dev/null -- ../kits/mcp/node_modules/.bin/executor web --foreground --hostname 127.0.0.1 --port 19788 \
  --auth-token vp_mcp_test_executor_auth_0123456789 >"$mcp_dir/executor.log" 2>&1 &
mcp_pids+=("$!")
wait_until 30 port_up 19788 || exit 1
MCP_TOKEN=$mcp_ph node ../kits/mcp/executor-check.js >"$mcp_dir/executor-result.json" 2>"$mcp_dir/executor.err"
check "mcp: Executor 1.6.11 local mode resolves an account placeholder and calls through vp with CA verification" \
  "true" "$(jq -r .ok "$mcp_dir/executor-result.json" 2>/dev/null)"
check "mcp: Executor outbound requests all authenticate with the swapped dummy credential" "true" \
  "$(tail -n +"$((mcp_before + 1))" "$mcp_dir/ledger.jsonl" | jq -s 'length > 0 and all(.[]; .authorized)')"
check "mcp: no broker credential in Executor data, responses, logs or client files" "0" \
  "$(grep -rlaF "$real_github" "$mcp_dir" | wc -l)"
