$vp secret add smoke-op-db 'op:op://fixture-mock/Prod DB/password' >/dev/null
check "vp secret add: a bare op:// reference, as vp store list prints it, is stored as op:op://" "secret smoke-op-bare saved|op:op://fixture-mock/Prod DB/password" \
  "$($vp secret add smoke-op-bare 'op://fixture-mock/Prod DB/password')|$($vp secret list | awk -F'\t' '$1 == "smoke-op-bare" {print $2}')"
$vp secret rm smoke-op-bare >/dev/null
check "vp version: the broker and the machine client say their version" "vp $(sed -n 's/^version = \"\(.*\)\"/\1/p' ../Cargo.toml | head -1) (broker)|1" \
  "$($vp version | head -1)|$(../target/release/vp-machine version | grep -c '(machine client)$')"
check "vp version: a broker without the updater says so, and makes no request to find out" "automatic updates: not set up on this install (run the install line again)" "$($vp version | sed -n 2p)"
cat_local=$(catalog)
check "catalog: served to a registered machine" "200" "$(head -1 <<<"$cat_local")"
check "catalog: \$VP_CATALOG is on the machine endpoint (9094), and 9093 is closed" "http://127.0.0.1:9094/v1/catalog closed" \
  "$($vp run -- sh -c 'echo "http://${VP_CATALOG#*@}"') $( (exec 3<>/dev/tcp/127.0.0.1/9093) 2>/dev/null && echo open || echo closed)"
exec 7<>/dev/tcp/127.0.0.1/9094
check "catalog: answered while another connection idles" "200" "$($vp run -- sh -c 'curl -s -m 2 -o /dev/null -w "%{http_code}" "$VP_CATALOG"')"
exec 7<&-
cat_warn=$(VP_NO_RELOAD=1 VP_OUT=/tmp/smoke-catalog-flag.yaml timeout 2 $vp serve --interval 60 --catalog 127.0.0.1:9093 2>&1 >/dev/null)
check "catalog: --catalog is accepted, ignored with a warning, and binds nothing" "1 closed" \
  "$(grep -c -- '--catalog is ignored' <<<"$cat_warn") $( (exec 3<>/dev/tcp/127.0.0.1/9093) 2>/dev/null && echo open || echo closed)"
check "catalog: shows this machine's grant" "mock-openai-key	granted as OPENAI_API_KEY" "$(row "mock-openai-key	granted as OPENAI_API_KEY" <<<"$cat_local")"
fake_vault_check "catalog: 1Password fields not added to vp are hidden from agents" "0" "$(grep -c -e 'str1/live' -e 'Stripe ✨' <<<"$cat_local")"
ng="smoke-op-db	not granted. Grant it: $VP_UI_URL/grant?machine=local&secret=smoke-op-db"
check "catalog: an added 1Password field shows by its secret name only, with its grant link" "$ng|0" \
  "$(row "$ng" <<<"$cat_local")|$(grep -c 'Prod DB/password' <<<"$cat_local")"
check "catalog: empty 1Password fields and unset dates skipped" "0" "$(grep -c -e 'OpenAI/username' -e 'OpenAI/expires' <<<"$cat_local")"
check "catalog: no values, real or 1Password" "0" "$(grep -cF -e MOCK-op -e "$real_openai" <<<"$cat_local")"
check "vp op list: owner sees every reference, no values" "7|0" \
  "$(VP_OP=./fakes/fake-op VP_OP_VAULT=fixture-mock $vp op list 2>/dev/null | tee /tmp/op-list | grep -c '^op://')|$(grep -c MOCK-op /tmp/op-list)"
check "catalog: unregistered address refused" "403" "$(catalog 127.0.0.2 | head -1)"
cat_tok=$($vp machine add smoke-cat 127.0.0.2 | enroll_other)
ng="mock-openai-key	not granted. Grant it: $VP_UI_URL/grant?machine=smoke-cat&secret=mock-openai-key"
check "catalog: another machine doesn't see this machine's grants, and gets its own link" "$ng" "$(catalog 127.0.0.2 "$cat_tok" | row "$ng")"
check "catalog: each request logged with its machine" "200 smoke-cat" \
  "$(grep '"event":"catalog"' .state/vp.log | tail -1 | jq -r '"\(.status) \(.machine)"')"
check "catalog: its own address without its token is refused" "401" "$(catalog 127.0.0.2 vpm_0000 | head -1)"
$vp machine rm smoke-cat >/dev/null
$vp secret rm smoke-op-db >/dev/null
