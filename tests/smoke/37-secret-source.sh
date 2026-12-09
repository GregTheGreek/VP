check "secret source: a file the proxy can't read is refused with the paste command, nothing stored" "1 0" \
  "$($vp secret add smoke-src-gone file:/nonexistent/smoke-key 2>&1 | grep -c "can't read /nonexistent/smoke-key.*vp secret paste smoke-src-gone") $($vp secret list | grep -c '^smoke-src-gone')"
check "secret paste: a name that can't be a vault file is refused, nothing stored" "1 0" \
  "$(echo MOCK-x | $vp secret paste ../smoke-x 2>&1 | grep -c 'invalid name') $($vp secret list | grep -c 'smoke-x')"
check "secret paste: an empty paste is refused, nothing stored" "1 0" \
  "$(printf '\n' | $vp secret paste smoke-empty 2>&1 | grep -c 'no key entered for smoke-empty') $($vp secret list | grep -c '^smoke-empty')"
pasted=$(printf '  MOCK-pasted-key\n' | $vp secret paste smoke-pasted)
check "secret paste: piped in, trimmed, kept 0600 in the broker's vault as a file: source" \
  "saved file:$PWD/.state/vault/smoke-pasted 600 MOCK-pasted-key" \
  "$(grep -o saved <<<"$pasted") $($vp secret list | awk -F'\t' '$1 == "smoke-pasted" {print $2}') $(stat -c %a .state/vault/smoke-pasted) $(cat .state/vault/smoke-pasted)"
ph=$($vp grant smoke-pasted --machine local --var SMOKE_PASTED --host httpbin.org --path '/anything/pasted/*' 2>/dev/null | cut -d= -f2)
check "secret paste: a grant swaps the pasted key" "Bearer MOCK-pasted-key" "$(call GET https://httpbin.org/anything/pasted/a "$ph")"
printf 'MOCK-moved-key' >.state/vault/smoke-moved
$vp secret add smoke-pasted "file:$PWD/.state/vault/smoke-moved" >/dev/null
check "secret source: a secret's new source reaches its live grants without granting again" "Bearer MOCK-moved-key" \
  "$(call GET https://httpbin.org/anything/pasted/b "$ph")"
printf 'MOCK-repasted-key' | $vp secret paste smoke-pasted >/dev/null
check "secret paste: pasting again replaces the key its live grants swap" "Bearer MOCK-repasted-key" \
  "$(call GET https://httpbin.org/anything/pasted/c "$ph")"
$vp secret rm smoke-pasted >/dev/null
rm -f .state/vault/smoke-pasted .state/vault/smoke-moved
printf 'MOCK-rm-key' | $vp secret paste smoke-rmkey >/dev/null
$vp secret rm smoke-rmkey >/dev/null
check "secret rm: a pasted key's vault file is deleted with the secret, so the real key leaves the disk and later backups" "0" \
  "$(ls .state/vault | grep -c '^smoke-rmkey$')"
rm -f .state/vault/smoke-rmkey
printf 'MOCK-rm-down-key' | $vp secret paste smoke-rmdown >/dev/null
VP_MGMT=127.0.0.1:9 $vp secret rm smoke-rmdown >/dev/null 2>&1
check "secret rm: a pasted key's vault file is deleted even when the proxy reload fails, so no orphan key stays on the disk" "0 0" \
  "$(ls .state/vault | grep -c '^smoke-rmdown$') $($vp secret list | grep -c '^smoke-rmdown')"
rm -f .state/vault/smoke-rmdown
check "secret source: the broker's own state files, such as its management token, are refused as a secret's source" "0" \
  "$($vp secret add smoke-src-state "file:$PWD/.state/mgmt-token" >/dev/null 2>&1; $vp secret list | grep -c '^smoke-src-state')"
$vp secret rm smoke-src-state >/dev/null 2>&1
printf 'MOCK-repoint-key' | $vp secret paste smoke-repoint >/dev/null
printf 'MOCK-elsewhere' >.state/vault/smoke-elsewhere
$vp secret add smoke-repoint "file:$PWD/.state/vault/smoke-elsewhere" >/dev/null
$vp secret rm smoke-repoint >/dev/null
check "secret rm: a pasted key whose secret was pointed elsewhere with vp secret add is gone too, and the other file stays" "0 1" \
  "$(ls .state/vault | grep -c '^smoke-repoint$') $(ls .state/vault | grep -c '^smoke-elsewhere$')"
rm -f .state/vault/smoke-repoint .state/vault/smoke-elsewhere
printf 'MOCK-alias-key' | $vp secret paste smoke-alias-a >/dev/null
check "secret source: another secret can't name a pasted key's vault file, which vp secret rm of its owner deletes" "2 0" \
  "$(for p in "$PWD/.state/vault/smoke-alias-a" .state/vault/smoke-alias-a; do $vp secret add smoke-alias-b "file:$p" 2>&1; done | grep -c "smoke-alias-a's pasted key") $($vp secret list | grep -c '^smoke-alias-b')"
$vp secret rm smoke-alias-b >/dev/null 2>&1; $vp secret rm smoke-alias-a >/dev/null
rm -f .state/vault/smoke-alias-a
