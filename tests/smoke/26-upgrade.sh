old=$($vp grant mock-openai-key --machine local --host httpbin.org --path '/anything/names/*' --var SMOKE_LEGACY 2>/dev/null | cut -d= -f2)
legacy=ph_legacy_dup_$(openssl rand -hex 12)
awk -F'\t' -v OFS='\t' -v old="$old" -v ph="$legacy" '$2 == old {$1 = "1e9ac1d0"; $2 = ph; print}' .state/grants.tsv >>.state/grants.tsv
$vp apply >/dev/null
check "upgrade: vp env, vp run and vp list see one active grant per variable, the newest" "SMOKE_LEGACY=$legacy|$legacy|revoked" \
  "$($vp env local | grep '^SMOKE_LEGACY=' | paste -sd' ')|$(printf 'SMOKE_LEGACY proxy\n' | $vp run --schema /dev/stdin -- printenv SMOKE_LEGACY)|$($vp list | awk -F'\t' -v id="$(rules_id "$old")" '$1 "" == id {print $8}')"
check "upgrade: the older duplicate's placeholder is refused by the proxy" "credential_revoked" \
  "$(prun curl -s -X POST -H "Authorization: Bearer $old" $names_url | jq -r .error)"
bad=ph_legacy_bad_$(openssl rand -hex 12)
awk -F'\t' -v OFS='\t' -v ph="$bad" '$2 == "ph_fixture_github_2b81d4c7a90e3f16" {$1 = "2e9ac1d0"; $2 = ph; $5 = "HTTPS_PROXY"; print}' .state/grants.tsv >>.state/grants.tsv
$vp apply >/dev/null
check "upgrade: a grant from before names were checked can't set HTTPS_PROXY; vp env skips it too" "proxy 0 1" \
  "$(cd / && VP_CA="$here/.state/ca/ca.crt" "$here/$vp" run -- sh -c 'case $HTTPS_PROXY in *127.0.0.1:8080*) echo proxy;; *) echo "$HTTPS_PROXY";; esac' 2>/dev/null) $($vp env local 2>/dev/null | grep -c "$bad") $($vp env local 2>&1 >/dev/null | grep -c 'grant 2e9ac1d0 skipped')"
$vp revoke 2e9ac1d0 >/dev/null
awk -F'\t' -v OFS='\t' '$5 == "WEBHOOK_SECRET" && $13 == "passthrough" && $11 == "0" {$1 = "3e9ac1d0"; $5 = "LD_PRELOAD"; print; exit}' .state/grants.tsv >>.state/grants.tsv
check "upgrade: a passthrough grant from before names were checked never releases its value as LD_PRELOAD" "0 0 unset" \
  "$(curl -s -H "Authorization: Bearer $(cat "$VP_TOKEN_FILE")" 'http://127.0.0.1:9094/v1/env?release=LD_PRELOAD' | grep -c '^LD_PRELOAD') $(awk -F'\t' '$2 == "released" && $3 == "3e9ac1d0"' .state/events.tsv | wc -l) $(cd / && VP_CA="$here/.state/ca/ca.crt" "$here/$vp" run -- sh -c 'echo ${LD_PRELOAD-unset}' 2>/dev/null)"
$vp revoke 3e9ac1d0 >/dev/null
awk -F'\t' -v OFS='\t' '$5 == "WEBHOOK_SECRET" && $13 == "passthrough" && $11 == "0" {$1 = "4e9ac1d0"; $5 = "SMOKE_LEGACY_PLAIN"; print; exit}' .state/grants.tsv >>.state/grants.tsv
check "upgrade: a passthrough grant from before the credential shapes is not released under its plain name, and vp run says why" "403 0 1" \
  "$(curl -s -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $(cat "$VP_TOKEN_FILE")" 'http://127.0.0.1:9094/v1/env?release=SMOKE_LEGACY_PLAIN') $(awk -F'\t' '$2 == "released" && $3 == "4e9ac1d0"' .state/events.tsv | wc -l) $(echo 'SMOKE_LEGACY_PLAIN passthrough' | $vp run --schema /dev/stdin -- printenv SMOKE_LEGACY_PLAIN 2>&1 | grep -c 'grant 4e9ac1d0 releases the real value as SMOKE_LEGACY_PLAIN')"
check "upgrade: that grant doesn't block a run that doesn't ask for it" "ok" "$(echo 'WEBHOOK_SECRET passthrough' | $vp run --schema /dev/stdin -- sh -c 'test -n "$WEBHOOK_SECRET" && echo ok' 2>/dev/null)"
$vp revoke 4e9ac1d0 >/dev/null
revoke_smoke_local
revival_old=$($vp grant mock-openai-key --machine local --host httpbin.org --path '/anything/names/*' --var SMOKE_LEGACY_EXPIRY 2>/dev/null | cut -d= -f2)
revival_new=ph_legacy_expiry_$(openssl rand -hex 12)
revival_until=$(($(date +%s) + 5))
awk -F'\t' -v OFS='\t' -v old="$revival_old" -v ph="$revival_new" -v until="$revival_until" '$2 == old {$1 = "5e9ac1d0"; $2 = ph; $10 = until; print}' .state/grants.tsv >>.state/grants.tsv
$vp apply >/dev/null
check "upgrade: a legacy duplicate supersedes the older grant before its TTL ends" "$revival_new credential_revoked" \
  "$($vp env local | sed -n 's/^SMOKE_LEGACY_EXPIRY=//p') $(prun curl -s -X POST -H "Authorization: Bearer $revival_old" "$names_url" | jq -r .error)"
while (( $(date +%s) <= revival_until )); do sleep 0.2; done
$vp apply >/dev/null
check "upgrade: expiry of a legacy replacement never restores the older grant's environment authority" "0" \
  "$($vp env local | grep -c '^SMOKE_LEGACY_EXPIRY=')"
check "upgrade: expiry of a legacy replacement never restores the older placeholder's proxy authority" "credential_revoked" \
  "$(prun curl -s -X POST -H "Authorization: Bearer $revival_old" "$names_url" | jq -r --arg real "Bearer $real_openai" '.error // (if (.received.Authorization | values | @base64d | @base64d) == $real then "swapped" else "unexpected-response" end)')"
legacy_successor() {
  local var=$1 expires=$2 revoked=$3 old new
  old=$($vp grant mock-openai-key --machine local --host httpbin.org --path '/anything/names/*' --var "$var" 2>/dev/null | cut -d= -f2)
  new=ph_legacy_end_$(openssl rand -hex 12)
  awk -F'\t' -v OFS='\t' -v old="$old" -v ph="$new" -v lim="$expires" -v rev="$revoked" -v id="$(openssl rand -hex 4)" '$2 == old {$1 = id; $2 = ph; $10 = lim; $11 = rev; print}' .state/grants.tsv >>.state/grants.tsv
  $vp apply >/dev/null
  echo "$old"
}
legacy_old_state() {
  echo "$($vp env local | grep -c "^$1=") $(prun curl -s -X POST -H "Authorization: Bearer $2" "$names_url" | jq -r '.error // "swapped"')"
}
ended_old=$(legacy_successor SMOKE_LEGACY_ENDED $(($(date +%s) - 60)) 0)
check "upgrade: a legacy successor that expired before the first read still supersedes the older grant" "0 credential_revoked" "$(legacy_old_state SMOKE_LEGACY_ENDED "$ended_old")"
$vp prune --older-than 1s >/dev/null
$vp apply >/dev/null
check "upgrade: pruning the expired legacy successor keeps the older grant revoked" "0 credential_revoked" "$(legacy_old_state SMOKE_LEGACY_ENDED "$ended_old")"
revoked_old=$(legacy_successor SMOKE_LEGACY_REVOKED 0 $(($(date +%s) - 60)))
check "upgrade: a revoked legacy successor still supersedes the older grant" "0 credential_revoked" "$(legacy_old_state SMOKE_LEGACY_REVOKED "$revoked_old")"
revoke_smoke_local
race_dir=$(mktemp -d)
race_v=.state/vault/smoke-race-v
echo mock-race-value >"$race_v"
$vp secret add smoke-race-secret fixture:vault/smoke-race-v >/dev/null
$vp grant smoke-race-secret --machine local --mode passthrough --var SMOKE_RACE_TOKEN >/dev/null 2>&1
race_id=$($vp list | awk -F'\t' '$2 == "local" && $4 == "SMOKE_RACE_TOKEN" && $8 !~ /^(revoked|expired)$/ {print $1}')
rm "$race_v"
mkfifo "$race_v"
curl -s -m 30 -o "$race_dir/body" -w '%{http_code}' -H "Authorization: Bearer $(cat "$VP_TOKEN_FILE")" 'http://127.0.0.1:9094/v1/env?release=SMOKE_RACE_TOKEN' >"$race_dir/code" &
race_curl=$!
timeout 20 bash -c 'exec 9>"$1"; sleep 0.5; $2 revoke "$3" >/dev/null; echo mock-race-value >&9' _ "$race_v" "$here/$vp" "$race_id"
wait "$race_curl"
check "release: a grant revoked while its value is being read is refused, with no released row after the revoke" "409 0 0" \
  "$(cat "$race_dir/code") $(grep -c "$(printf mock-race-value | od -An -tx1 | tr -d " \n")" "$race_dir/body") $(awk -F'\t' '$2 == "released" && $3 == "'"$race_id"'"' .state/events.tsv | wc -l)"
rm -rf "$race_dir" "$race_v"
$vp secret rm smoke-race-secret >/dev/null
