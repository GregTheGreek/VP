out=$($vp check --json); rc=$?
check "check: the broker's proxy, a readable secret and enrolled machines pass, and the exit code follows ok" "$([[ $(jq .ok <<<"$out") == true ]] && echo 0 || echo 1) 1 1 1" \
  "$rc $(jq '[.checks[] | select(.name == "proxy" and .status == "ok")] | length' <<<"$out") $(jq '[.checks[] | select(.name == "secret" and (.detail | startswith("mock-openai-key:")) and .status == "ok")] | length' <<<"$out") $(jq '[.checks[] | select(.name == "machines" and .status == "ok")] | length' <<<"$out")"
VP_FAKE_STORE_A=$PWD/.fake-stores/a $vp secret add smoke-check-gone fakea:smoke-check-gone/credential >/dev/null
out=$(VP_FAKE_STORE_A=$PWD/.fake-stores/a $vp check 2>&1); rc=$?
check "check: a secret its password manager doesn't return fails it, naming the secret and the fix" "1 1 1" \
  "$rc $(grep -c '^fail  secret: smoke-check-gone: Fake store A: .*Next: fix the reference with vp secret add smoke-check-gone' <<<"$out") $(grep -c 'something above failed' <<<"$out")"
$vp secret rm smoke-check-gone >/dev/null
out=$(../target/release/vp-machine check --json); rc=$?
check "check: a working machine passes: token, broker, CA, proxy and its grants" "0 true ok ok ok ok ok" \
  "$rc $(jq .ok <<<"$out") $(jq -r '[.checks[] | .status] | join(" ")' <<<"$out")"
out=$(VP_TOKEN_FILE=/nonexistent ../target/release/vp-machine check --json); rc=$?
check "check: a machine without its token fails, and says to pair it" "1 false fail 1" \
  "$rc $(jq .ok <<<"$out") $(jq -r '.checks[] | select(.name == "token") | .status' <<<"$out") $(jq '[.checks[] | select(.name == "token" and (.next | contains("vp pair")))] | length' <<<"$out")"
out=$(VP_OP=./fakes/fake-op VP_OP_VAULT=fixture-mock $vp check --json)
check "check: each connected store is checked by name" "ok 1Password (fixture-mock) answers" \
  "$(jq -r '.checks[] | select(.name == "store" and (.detail | startswith("1Password"))) | "\(.status) \(.detail)"' <<<"$out")"
out=$(VP_OP=$PWD/.state/no-op-cli/op VP_OP_VAULT=fixture-mock $vp check --json)
check "check: a store whose CLI isn't installed fails, saying so and that no restart is needed" "fail 1 1" \
  "$(jq -r '.checks[] | select(.name == "store" and (.detail | startswith("1Password"))) | "\(.status) \(.detail | test("no-op-cli/op. on this broker, and it isn.t installed")) \(.next | test("no restart"))"' <<<"$out" | sed 's/true/1/g')"
check "check: a proxy that doesn't answer says to run vp restart proxy" "1" "$(VP_MGMT=127.0.0.1:1 $vp check 2>&1 | grep -c '^fail  proxy: .*Next: vp restart proxy$')"
python3 -c 'import socket, time; s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1); s.bind(("127.0.0.1", 19911)); s.listen(8); time.sleep(30)' & held_pid=$!
for _ in $(seq 50); do (exec 3<>/dev/tcp/127.0.0.1/19911) 2>/dev/null && break; sleep 0.1; done
out=$(VP_BROKER=http://127.0.0.1:19911 $vp check 2>&1)
kill $held_pid 2>/dev/null
check "check: a machine endpoint that accepts connections but never answers fails, naming it and how to unblock it" "1 1" \
  "$(grep -c '^fail  endpoint: 127.0.0.1:19911 accepts connections but never answers them\. Next: something between the port and the program holds them' <<<"$out") $(grep -c 'something above failed' <<<"$out")"
check "check: a machine endpoint that refuses is still only a warning (a NAT that doesn't loop back)" "1" "$(VP_BROKER=http://127.0.0.1:1 $vp check 2>&1 | grep -c '^warn  endpoint: http://127.0.0.1:1 doesn.t answer from here')"
