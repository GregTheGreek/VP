enroll_with() { curl -s -X POST -H "Authorization: Bearer $1" -w '\n%{http_code}' http://127.0.0.1:9094/v1/enroll; }
check "machine key: --count is required, nothing stored" "1 0" \
  "$($vp machine key --ttl 10m 2>&1 | grep -c -- '--count is required') $($vp machine key list | wc -l)"
check "machine key: a secret no preset matches needs its provider named" "1" \
  "$($vp machine key --count 2 --grant mock-webhook-secret 2>&1 | grep -c 'no provider preset matches mock-webhook-secret, so name one: --grant mock-webhook-secret=PROVIDER')"
out=$($vp machine key --count 1 --name-prefix smoke-word- --grant mock-openai-key)
check "machine key: a secret whose name holds a provider's name gets that preset" "1" "$(grep -c 'each granted: mock-openai-key=openai' <<<"$out")"
$vp machine key rm "$(sed -n 's/^machine key \([0-9a-f]*\):.*/\1/p' <<<"$out")" >/dev/null
out=$($vp machine key --count 2 --ttl 10m --name-prefix smoke-sw- --grant mock-openai-key=openai)
key=$(sed -n 's/^key: //p' <<<"$out") kid=$(sed -n 's/^machine key \([0-9a-f]*\):.*/\1/p' <<<"$out")
check "machine key: printed once, with its limits and grants" "vpk 1 1" \
  "${key:0:3} $(grep -c 'up to 2 machine(s), named smoke-sw-1, smoke-sw-2 and on' <<<"$out") $(grep -c 'each granted: mock-openai-key=openai' <<<"$out")"
check "machine key: only its hash is kept" "0 1" "$(grep -c "$key" .state/machine-keys.tsv) $(grep -c "$(printf %s "$key" | sha256sum | cut -c1-64)" .state/machine-keys.tsv)"
check "machine key: the installer's endpoints answer it" "200" \
  "$(curl -s -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $key" http://127.0.0.1:9094/v1/ca.crt)"
one=$(enroll_with "$key") two=$(enroll_with "$key") three=$(enroll_with "$key")
tok1=$(awk -F'\t' '$1 == "token" {print $2}' <<<"$one") tok2=$(awk -F'\t' '$1 == "token" {print $2}' <<<"$two")
check "machine key: each use enrolls a new machine with its own token, until the count is used up" "smoke-sw-1 smoke-sw-2 vpm vpm differ 403 used up" \
  "$(awk -F'\t' '$1 == "machine" {print $2}' <<<"$one") $(awk -F'\t' '$1 == "machine" {print $2}' <<<"$two") ${tok1:0:3} ${tok2:0:3} $([[ $tok1 != "$tok2" ]] && echo differ) $(tail -1 <<<"$three") $(grep -o 'used up' <<<"$three" | head -1)"
check "machine key: a used-up key no longer opens the installer" "401" \
  "$(curl -s -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $key" http://127.0.0.1:9094/v1/ca.crt)"
check "machine key: an enrolled machine sees the grants the key carried, under its own token" "1" \
  "$(VP_TOKEN=$tok1 VP_TOKEN_FILE=/nonexistent ../target/release/vp-machine list --json 2>/dev/null | jq '[.granted[]? | select(.status == "active" and .var == "OPENAI_API_KEY" and .host == "api.openai.com")] | length')"
check "machine key: a key it never issued is refused" "401" "$(enroll_with vpk_0000000000000000 | tail -1)"
out=$($vp machine key --count 1 --name-prefix smoke-tt- --grant mock-openai-key=openai --grant-ttl 2h)
tt=$(enroll_with "$(sed -n 's/^key: //p' <<<"$out")" | awk -F'\t' '$1 == "machine" {print $2}')
check "machine key: --grant-ttl ends each machine's grants that long after it enrolls" "1" \
  "$($vp list --json | jq --arg m "$tt" '[.grants[] | select(.machine == $m and .status == "active" and .expires_at != null and .expires_at - now > 7000 and .expires_at - now <= 7200)] | length')"
$vp revoke --machine "$tt" >/dev/null 2>&1; $vp machine rm "$tt" >/dev/null 2>&1
out=$($vp machine key --count 5 --name-prefix smoke-rm-)
key=$(sed -n 's/^key: //p' <<<"$out") kid=$(sed -n 's/^machine key \([0-9a-f]*\):.*/\1/p' <<<"$out")
$vp machine key rm "$kid" >/dev/null
check "machine key: a removed key enrolls nothing" "401 0" "$(enroll_with "$key" | tail -1) $($vp machine list | grep -c '^smoke-rm-')"
check "machine add --grant: adds the machine and grants the secret with the named preset" "1 1" \
  "$($vp machine add smoke-ga any --grant mock-openai-key=openai 2>&1 | grep -c 'grant [0-9a-f]* created: secret mock-openai-key as OPENAI_API_KEY for api.openai.com (openai preset)') $($vp audit --machine smoke-ga | grep -m1 -c issued)"
check "machine add --grant: an unknown secret stops before the machine is saved" "1 0" \
  "$($vp machine add smoke-gb any --grant nope 2>&1 | grep -c 'unknown secret nope') $($vp machine list | grep -c '^smoke-gb')"
printf 'MOCK-gone' >.state/vault/smoke-key-gone
$vp secret add smoke-key-gone "fixture:vault/smoke-key-gone" >/dev/null
out=$($vp machine key --count 2 --name-prefix smoke-orph- --grant smoke-key-gone=openai)
$vp secret rm smoke-key-gone >/dev/null; rm -f .state/vault/smoke-key-gone
enroll_with "$(sed -n 's/^key: //p' <<<"$out")" >/dev/null
check "machine key: an enrollment whose grant can't be made saves no machine and uses none of the count" "0 2 left" \
  "$($vp machine list | grep -c '^smoke-orph-') $($vp machine key list | grep 'smoke-orph-' | cut -f3 | cut -d' ' -f1-2)"
for m in $($vp machine list | cut -f1 | grep '^smoke-orph-'); do $vp machine rm "$m" >/dev/null 2>&1; done
if [[ $EUID == 0 ]]; then
  echo "SKIP  machine key grant fault (running as root: a read-only events.tsv would not refuse the append)"
else
  out=$($vp machine key --count 2 --name-prefix smoke-fault- --grant mock-openai-key=openai)
  fkey=$(sed -n 's/^key: //p' <<<"$out")
  chmod 0400 .state/events.tsv
  failed=$(enroll_with "$fkey" | tail -1)
  chmod 0600 .state/events.tsv
  check "machine key: an enrollment whose grant fails to record is refused, saves no machine and uses none of the count" "403 0 2 left" \
    "$failed $($vp machine list | grep -c '^smoke-fault-') $($vp machine key list | grep 'smoke-fault-' | cut -f3 | cut -d' ' -f1-2)"
  fok=$(enroll_with "$fkey")
  check "machine key: the next enrollment takes the name and the slot the failed one left free" "smoke-fault-1 200 1 left" \
    "$(awk -F'\t' '$1 == "machine" {print $2}' <<<"$fok") $(tail -1 <<<"$fok") $($vp machine key list | grep 'smoke-fault-' | cut -f3 | cut -d' ' -f1-2)"
  for m in $($vp machine list | cut -f1 | grep '^smoke-fault-'); do $vp revoke --machine "$m" >/dev/null 2>&1; $vp machine rm "$m" >/dev/null 2>&1; done
  for k in $($vp machine key list | grep 'smoke-fault-' | cut -f1); do $vp machine key rm "$k" >/dev/null; done
fi
check "machine key and machine add --grant: a preset with no host of its own is refused up front, saving no key and no machine" "0 0 0" \
  "$($vp machine key --count 2 --name-prefix smoke-nohost- --grant mock-openai-key=supabase >/dev/null 2>&1; $vp machine key list | grep -c 'smoke-nohost-') $($vp machine add smoke-nohost any --grant mock-openai-key=supabase >/dev/null 2>&1; $vp machine list | grep -c '^smoke-nohost') $($vp machine list | grep -c '^smoke-nohost-')"
for k in $($vp machine key list | grep 'smoke-nohost-' | cut -f1); do $vp machine key rm "$k" >/dev/null; done
$vp machine rm smoke-nohost >/dev/null 2>&1
check "machine key: two --grant that would set the same variable are refused up front, rather than one silently replacing the other" "0" \
  "$($vp machine key --count 1 --name-prefix smoke-dupvar- --grant mock-openai-key=openai --grant mock-stripe-key=openai >/dev/null 2>&1; $vp machine key list | grep -c 'smoke-dupvar-')"
for k in $($vp machine key list | grep 'smoke-dupvar-' | cut -f1); do $vp machine key rm "$k" >/dev/null; done
out=$($vp machine key --count 2 --name-prefix smoke-af- --grant mock-openai-key=openai)
afkey=$(sed -n 's/^key: //p' <<<"$out")
bad=$(curl -s -X POST -H "Authorization: Bearer $afkey" -w '\n%{http_code}' 'http://127.0.0.1:9094/v1/enroll?after=0' | tail -1)
check "machine key: an enrollment with a bad deadline is refused before anything is written" "400 0 2 left" \
  "$bad $($vp machine list | grep -c '^smoke-af-') $($vp machine key list | grep 'smoke-af-' | cut -f3 | cut -d' ' -f1-2)"
af_now=$(date +%s)
af=$(curl -s -X POST -H "Authorization: Bearer $afkey" 'http://127.0.0.1:9094/v1/enroll?after=3600')
af_deadline=$(awk -F'\t' '$1 == "smoke-af-1" {print $2}' .state/leave-at.tsv)
af_expiry=$($vp list --json | jq -r '[.grants[] | select(.machine == "smoke-af-1" and .status == "active") | .expires_at] | first // 0 | floor')
check "machine key: ?after= puts the deadline on the machine in the same step that enrolls it, and its grants end by it" "smoke-af-1 1 1" \
  "$(awk -F'\t' '$1 == "machine" {print $2}' <<<"$af") $((af_deadline >= af_now + 3590 && af_deadline <= af_now + 3620)) $((af_expiry > 0 && af_expiry <= af_deadline))"
$vp revoke --machine smoke-af-1 >/dev/null 2>&1; $vp machine rm smoke-af-1 >/dev/null 2>&1
for k in $($vp machine key list | grep 'smoke-af-' | cut -f1); do $vp machine key rm "$k" >/dev/null; done
for m in smoke-sw-1 smoke-sw-2 smoke-ga; do $vp revoke --machine "$m" >/dev/null 2>&1; $vp machine rm "$m" >/dev/null 2>&1; done
for k in $($vp machine key list | cut -f1); do $vp machine key rm "$k" >/dev/null; done
