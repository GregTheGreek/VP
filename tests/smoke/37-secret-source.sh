check "secret source: a key kept on the broker, as a file or an environment variable, is refused with the password manager step; nothing stored" "3 0" \
  "$(for s in file:/etc/hostname env:SMOKE_SRC_KEY gcp:file:/etc/hostname; do $vp secret add smoke-src-local "$s" 2>&1; done | grep -c 'from a password manager only') $($vp secret list | grep -c '^smoke-src-local')"
check "secret paste: gone, so no key can be typed into the broker" "1 0" \
  "$(echo MOCK-x | $vp secret paste smoke-src-paste 2>&1 | grep -c 'usage:') $($vp secret list | grep -c '^smoke-src-paste')"
printf 'MOCK-first-key' >.state/vault/smoke-src-first
printf 'MOCK-moved-key' >.state/vault/smoke-src-moved
$vp secret add smoke-src fixture:vault/smoke-src-first >/dev/null
ph=$($vp grant smoke-src --machine local --var SMOKE_SRC --host httpbin.org --path '/anything/src/*' 2>/dev/null | cut -d= -f2)
check "secret source: a grant swaps the store's value" "Bearer MOCK-first-key" "$(call GET https://httpbin.org/anything/src/a "$ph")"
$vp secret add smoke-src fixture:vault/smoke-src-moved >/dev/null
check "secret source: a secret's new reference reaches its live grants without granting again" "Bearer MOCK-moved-key" \
  "$(call GET https://httpbin.org/anything/src/b "$ph")"
$vp secret rm smoke-src >/dev/null
rm -f .state/vault/smoke-src-first .state/vault/smoke-src-moved

legacy=$PWD/.state/vault/smoke-legacy
printf 'MOCK-legacy-key' >"$legacy"
printf 'smoke-legacy\tfile:%s\n' "$legacy" >>.state/secrets.tsv
lph=$($vp grant smoke-legacy --machine local --var SMOKE_LEGACY --host httpbin.org --path '/anything/legacy/*' 2>/dev/null | cut -d= -f2)
check "legacy local key: a key an older broker kept keeps working after the upgrade" "Bearer MOCK-legacy-key" \
  "$(call GET https://httpbin.org/anything/legacy/a "$lph")"
check "legacy local key: vp check fails it, with the step that moves it into a password manager" "1" \
  "$($vp check 2>&1 | grep -c '^fail  secret: smoke-legacy: kept on this broker .*vp store switch SCHEME')"
mkdir -p .fake-stores/a/smoke-legacy
printf 'MOCK-legacy-in-store' >.fake-stores/a/smoke-legacy/credential
out=$(VP_FAKE_STORE_A=$PWD/.fake-stores/a $vp store switch fakea 2>&1)
check "legacy local key: vp store switch finds the item named like the secret, repoints it, and deletes the local file" \
  "1 fakea:smoke-legacy/credential gone" \
  "$(grep -c "secret smoke-legacy: file:$legacy (on this broker) -> fakea:smoke-legacy/credential" <<<"$out") $($vp secret list | awk -F'\t' '$1 == "smoke-legacy" {print $2}') $([[ -e $legacy ]] && echo left || echo gone)"
check "legacy local key: its live grant swaps the password manager's value" "Bearer MOCK-legacy-in-store" \
  "$(call GET https://httpbin.org/anything/legacy/b "$lph")"
$vp secret rm smoke-legacy >/dev/null
VP_OP=./fakes/fake-op VP_OP_VAULT=fixture-mock $vp store use op >/dev/null
rm -rf .fake-stores/a/smoke-legacy "$legacy"
