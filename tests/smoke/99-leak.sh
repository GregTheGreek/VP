leak_out=$({
  cat .state/vp.log .state/audit.log* 2>/dev/null
  $vp list; $vp list --json; away list; away list --json
  $vp audit --json
  $vp store list 2>&1; $vp secret list; $vp connect list
  catalog
  for path in state stores op audit; do uapi "$ui/api/$path"; done
  curl -s "$ui/" "$ui/app.js"
})
check "leak sweep: no dummy secret, OAuth token or client secret in logs, vp list, the catalog, store listings or the owner page" "0" \
  "$(grep -cF -e MOCK- -e ghu_mock_ -e ghr_mock_ -e oa_mock_ -e or_mock_ -e "$real_openai" -e "$real_github" -e "$real_webhook" <<<"$leak_out")"
check "leak sweep: no dummy secret in any state file outside the file store" "" \
  "$(grep -rlaF -e MOCK- -e ghu_mock_ -e ghr_mock_ -e oa_mock_ -e or_mock_ -e "$real_openai" -e "$real_github" -e "$real_webhook" .state --exclude-dir=vault --exclude-dir=e2e | sort | paste -sd' ')"
if [[ -d .state-audit-smoke ]]; then
  check "leak sweep: local and S3-compatible audit exports outside state contain no values, tokens or placeholders" "" \
    "$(grep -rlaF -e MOCK- -e ph_fixture_ -e ghu_mock_ -e ghr_mock_ -e oa_mock_ -e or_mock_ -e "$real_openai" -e "$real_github" -e "$real_webhook" .state-audit-smoke/exports .state-audit-smoke/remote | sort | paste -sd' ')"
  rm -rf .state-audit-smoke
fi
