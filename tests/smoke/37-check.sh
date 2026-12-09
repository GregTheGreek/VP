out=$($vp check --json); rc=$?
check "check: the broker's proxy, a readable secret and enrolled machines pass, and the exit code follows ok" "$([[ $(jq .ok <<<"$out") == true ]] && echo 0 || echo 1) 1 1 1" \
  "$rc $(jq '[.checks[] | select(.name == "proxy" and .status == "ok")] | length' <<<"$out") $(jq '[.checks[] | select(.name == "secret" and (.detail | startswith("mock-openai-key:")) and .status == "ok")] | length' <<<"$out") $(jq '[.checks[] | select(.name == "machines" and .status == "ok")] | length' <<<"$out")"
printf 'MOCK-check-gone' >.state/vault/smoke-check-gone
$vp secret add smoke-check-gone "file:$PWD/.state/vault/smoke-check-gone" >/dev/null
rm -f .state/vault/smoke-check-gone
out=$($vp check 2>&1); rc=$?
check "check: an unreadable secret fails it, naming the secret and the fix" "1 1 1" \
  "$rc $(grep -c '^fail  secret: smoke-check-gone: .*Next: vp secret paste smoke-check-gone' <<<"$out") $(grep -c 'something above failed' <<<"$out")"
$vp secret rm smoke-check-gone >/dev/null
out=$(../target/release/vp-machine check --json); rc=$?
check "check: a working machine passes: token, broker, CA, proxy and its grants" "0 true ok ok ok ok ok" \
  "$rc $(jq .ok <<<"$out") $(jq -r '[.checks[] | .status] | join(" ")' <<<"$out")"
out=$(VP_TOKEN_FILE=/nonexistent ../target/release/vp-machine check --json); rc=$?
check "check: a machine without its token fails, and says to pair it" "1 false fail 1" \
  "$rc $(jq .ok <<<"$out") $(jq -r '.checks[] | select(.name == "token") | .status' <<<"$out") $(jq '[.checks[] | select(.name == "token" and (.next | contains("vp pair")))] | length' <<<"$out")"
