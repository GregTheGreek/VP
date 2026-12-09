line=$($vp grant mock-aws-key --machine local --provider aws --host httpbin.org 2>/dev/null)
ph=${line#*=}
check "preset aws: AWS_ACCESS_KEY_ID, a 20-character AKIA placeholder" "AWS_ACCESS_KEY_ID AKIA 20" "${line%%=*} ${ph:0:4} ${#ph}"
check "preset aws: re-signed with the real key pair, valid signature" "$aws_real_id valid" "$(aws_call POST "$ph" anything)"
check "preset aws: another access key's signature passes untouched" "AKIAOTHERSMOKE000000 valid" \
  "$(aws_call POST AKIAOTHERSMOKE000000 other-secret other-secret)"
enc=$(printf %s "$ph" | od -An -tx1 | tr -d ' \n' | sed 's/../%&/g')
check "F1: AWS placeholder percent-encoded in a presigned query, from another address (deny_tokens decodes it as aws_auth does)" "credential_wrong_machine" \
  "$(curl -s --cacert .state/ca/ca.crt --interface 127.0.0.2 -x http://127.0.0.1:8080 "https://httpbin.org/anything/aws/?X-Amz-Algorithm=AWS4-HMAC-SHA256&X-Amz-Credential=$enc%2F20261120%2Fus-east-1%2Fsts%2Faws4_request&X-Amz-Date=20261120T000000Z&X-Amz-SignedHeaders=host&X-Amz-Signature=00" | jq -r '.error // (.received.Authorization | values | @base64d | @base64d)' | sed "s/$aws_real_id/REAL/")"
ph_ro=$($vp grant mock-aws-key --machine local --provider aws --host httpbin.org --read-only 2>/dev/null | cut -d= -f2)
check "preset aws --read-only: GET re-signed" "$aws_real_id valid" "$(aws_call GET "$ph_ro" anything)"
check "preset aws --read-only: POST refused, outside its rules" "403 credential_outside_rules" \
  "$(prun curl -s -X POST --aws-sigv4 aws:amz:us-east-1:execute-api --user "$ph_ro:x" -w '\n%{http_code}' https://httpbin.org/anything/aws |
    { out=$(cat); echo "${out##*$'\n'} $(jq -r .error <<<"${out%$'\n'*}")"; })"
check "preset aws: the real secret is not in the agent's env" "0" \
  "$(prun env | grep -cF "$aws_real_secret"; :)"
$vp revoke "$ph" >/dev/null
check "preset aws: revoked placeholder fails loudly" "403 credential_revoked" \
  "$(prun curl -s --aws-sigv4 aws:amz:us-east-1:execute-api --user "$ph:x" -w '\n%{http_code}' https://httpbin.org/anything/aws |
    { out=$(cat); echo "${out##*$'\n'} $(jq -r .error <<<"${out%$'\n'*}")"; })"
check "preset aws: audit (re-signed, refused from another address, rejected after revoke)" "swapped rejected:wrong_machine rejected:revoked" "$(events "$ph")"
check "preset aws --read-only: audit" "swapped rejected:outside_rules" "$(events "$ph_ro")"
revoke_smoke_local
budget_aws=$($vp grant mock-aws-key --machine local --provider aws --host httpbin.org --var AWS_BUDGET_KEY --rate 3/min --max-requests 2 2>/dev/null | cut -d= -f2)
check "budgets AWS: first request re-signs" "$aws_real_id valid" "$(aws_call POST "$budget_aws" anything)"
$vp apply >/dev/null
check "budgets AWS: reload preserves the second and final admission" "$aws_real_id valid" "$(aws_call POST "$budget_aws" anything)"
check "budgets AWS: SigV4 charges once and then returns the shared denial" "403 credential_max_requests" \
  "$(prun curl -s --aws-sigv4 aws:amz:us-east-1:execute-api --user "$budget_aws:x" -w '\n%{http_code}' https://httpbin.org/anything/aws |
    { out=$(cat); echo "${out##*$'\n'} $(jq -r .error <<<"${out%$'\n'*}")"; })"
check "budgets AWS: audit does not label the exhausted request as swapped" "swapped rejected:max_requests" "$(events "$budget_aws")"
revoke_smoke_local
