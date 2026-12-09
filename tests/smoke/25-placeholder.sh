ph_try() { $vp grant mock-openai-key --machine local --host httpbin.org --path '/anything/names/*' --var SMOKE_PH --placeholder "$1" 2>&1 >/dev/null | sed -n 1p; }
check "placeholder: --placeholder needs ph_ and 24+ safe characters" "3" \
  "$(for p in ph_mine 'ph_aB3$dE6fG9hJ2kL5mN8pQ1rS4' 'zz_aB3dE6fG9hJ2kL5mN8pQ1rS4tU'; do ph_try "$p"; done | grep -c 'a placeholder is ph_ and 24 to 128 characters')"
check "placeholder: --placeholder must be hard to guess" "2" \
  "$(for p in ph_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaa ph_abababababababababababab; do ph_try "$p"; done | grep -c 'too easy to guess')"
check "placeholder: --placeholder can't look like a real key" "2" \
  "$(for p in ph_sk_live_aB3dE6fG9hJ2kL5mN8pQ1 ph_ghp_aB3dE6fG9hJ2kL5mN8pQ1rS4; do ph_try "$p"; done | grep -c "reads as a real credential's prefix")"
check "placeholder: --placeholder can't contain, or sit inside, one on record" "2" \
  "$(for p in ph_fixture_openai_7f3a9c4e8b21d605X ph_fixture_openai_7f3a9c4e8b21d60; do ph_try "$p"; done | grep -c 'overlaps grant')"
custom=ph_Smoke_custom_$(openssl rand -hex 12)
ph_try $custom >/dev/null
check "placeholder: a good --placeholder is issued and swapped" "Bearer $real_openai" "$(prun curl -sS -X POST -H "Authorization: Bearer $custom" $names_url | jq -r '(.received.Authorization | values | @base64d | @base64d)')"
$vp revoke $custom >/dev/null
sleep 2
$vp prune --older-than 1s >/dev/null
check "placeholder: never issued again, even after pruning" "0 1" \
  "$(grep -c "$custom" .state/grants.tsv) $(ph_try $custom | grep -c 'was already issued')"
check "placeholder: events.tsv records each issued placeholder's hash, never the placeholder" "1 0" \
  "$(awk -F'\t' -v h="$(printf %s "$custom" | sha256sum | cut -c1-64)" '$2 == "issued" && $12 "" == h' .state/events.tsv | wc -l) $(grep -c "$custom" .state/events.tsv)"
rs=$(mktemp -d)
cp -a .state "$rs/s" && rm -rf "$rs/s/bin"
rvp() { VP_STATE=$rs/s VP_NO_RELOAD=1 VP_OUT=$rs/out.yaml $vp "$@"; }
rvp backup "$rs/old.vpbak" 2>/dev/null
late=ph_Smoke_late_$(openssl rand -hex 12)
rvp grant mock-openai-key --machine local --host httpbin.org --var SMOKE_LATE --placeholder "$late" >/dev/null 2>&1
rvp restore "$rs/old.vpbak" --key "$bk_key" --force >/dev/null 2>&1
check "placeholder: never issued again after restoring a backup taken before it" "0 1" \
  "$(grep -c "$late" "$rs/s/grants.tsv") $(rvp grant mock-openai-key --machine local --host httpbin.org --var SMOKE_LATE --placeholder "$late" 2>&1 | grep -c 'was already issued')"
pre=$(ls -d "$rs"/s.pre-restore-* 2>/dev/null | wc -l)
cp "$rs/s/placeholders.issued" "$rs/issued.ok"; printf '\xff\n' >>"$rs/s/placeholders.issued"
check "placeholder: restore refuses, changing nothing, when it can't read the issued placeholders" "1 same" \
  "$(rvp restore "$rs/old.vpbak" --key "$bk_key" --force 2>&1 | grep -c "cannot read the placeholders the current state issued") $(cmp -s "$rs/s/placeholders.issued" <(cat "$rs/issued.ok"; printf '\xff\n') && [[ $(ls -d "$rs"/s.pre-restore-* 2>/dev/null | wc -l) == "$pre" && ! -e $rs/s.restoring ]] && echo same)"
cp "$rs/issued.ok" "$rs/s/placeholders.issued"
rvp revoke --machine local >/dev/null 2>&1; sleep 2
prune_rc=0; rvp prune --older-than 1s >"$rs/prune.out" 2>&1 || prune_rc=$?
check "placeholder: pruning the revoked grants of a machine succeeds and leaves none of its rows" "0 0" \
  "$prune_rc $(awk -F'\t' '$12 == "local"' "$rs/s/grants.tsv" | wc -l)"
rm -f "$rs/s/placeholders.issued"
check "placeholder: never issued again with placeholders.issued deleted and its grants pruned (rebuilt from events.tsv)" "0 1" \
  "$(grep -c "$custom" "$rs/s/grants.tsv") $(rvp grant mock-openai-key --machine local --host httpbin.org --var SMOKE_PH2 --placeholder "$custom" 2>&1 | grep -c 'was already issued')"
rm -rf "$rs"
pt_id=$($vp grant mock-webhook-secret --machine local --mode passthrough --var SMOKE_PT_NAMES_KEY 2>&1 >/dev/null | awk '$1 == "grant" {print $2}')
check "passthrough: no placeholder minted, and --placeholder refused" "<empty> 1" \
  "$(awk -F'\t' -v id="$pt_id" '$1 "" == id {printf "%s", ($2 == "" ? "<empty>" : $2)}' .state/grants.tsv) $($vp grant mock-webhook-secret --machine local --mode passthrough --var SMOKE_PT_NAMES2_KEY --placeholder ph_Smoke_pt_9Qx2Lm7Vt4Rb8Kd1Zz 2>&1 | grep -c 'passthrough grant hands out the real value')"
$vp revoke "$pt_id" >/dev/null
