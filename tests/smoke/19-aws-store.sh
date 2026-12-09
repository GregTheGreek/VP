if [[ ! -x .state/bin/aws ]]; then
  echo "SKIP  aws store: no AWS CLI (setup.sh links one to .state/bin/aws)"
else
  (
    source ./fakes/mock-aws-sm.env
    awssm() { $VP_AWS secretsmanager "$@" --output json; }
    awsval() { awssm get-secret-value --secret-id "$1" | jq -r .SecretString; }
    revoke_smoke_local
    rm -f .fake-aws-sm/fail-writes
    want='aws:fixture/openai	us-east-1 › fixture/openai|aws:fixture/stripe#publishable_key	us-east-1 › fixture/stripe › publishable_key|aws:fixture/stripe#secret_key	us-east-1 › fixture/stripe › secret_key'
    check "aws list: every string secret and JSON key by reference; binary and nested-only ones left out" "$want" \
      "$($vp store list aws 2>/dev/null | tail -n +2 | cut -f1,2 | paste -sd'|')"
    check "aws list: no values" "0" "$($vp store list aws 2>&1 | grep -c MOCK-aws)"
    check "aws list: not offered on a broker without VP_AWS_SM_REGION" "1" "$(env -u VP_AWS_SM_REGION $vp store list aws 2>&1 | grep -c 'AWS Secrets Manager is not connected')"

    $vp secret add aws-openai aws:fixture/openai >/dev/null
    $vp secret add aws-stripe 'aws:fixture/stripe#secret_key' >/dev/null
    check "aws add: a secret by reference, whole value or one JSON key" "aws-openai	aws:fixture/openai|aws-stripe	aws:fixture/stripe#secret_key" \
      "$($vp secret list | grep '^aws-' | paste -sd'|')"
    check "aws add: a malformed reference is refused" "3 refused" "$(r=0; for s in 'aws:' 'aws:fixture/stripe#' 'aws:fixture stripe'; do
      $vp secret add aws-bad "$s" >/dev/null 2>&1 || r=$((r + 1)); done; echo "$r refused")"
    check "aws list: an added reference names its secret" "aws-openai" "$($vp store list aws 2>/dev/null | awk -F'\t' '$1 == "aws:fixture/openai" {print $3}')"

    cat=$(catalog)
    check "aws catalog: a key not added to vp is hidden from agents" "0" "$(grep -c publishable_key <<<"$cat")"
    check "aws catalog: an added one by its secret name only" "aws-openai	not granted|0" \
      "$(grep -o '^aws-openai	not granted' <<<"$cat")|$(grep -c '^aws:fixture/openai' <<<"$cat")"
    check "aws vp list: keys not added to vp are hidden" "0" "$($vp list --mine --json | grep -c publishable_key)"
    check "aws catalog and vp list: no values" "0" "$({ echo "$cat"; $vp list --mine --json; } | grep -c MOCK-aws)"

    stores=$(uapi $ui/api/stores)
    check "aws ui: the page lists AWS references by readable name, no values" "us-east-1 › fixture/stripe › publishable_key|0" \
      "$(jq -r '.fields[] | select(.store == "aws" and .ref == "aws:fixture/stripe#publishable_key") | .name' <<<"$stores")|$(grep -c MOCK-aws <<<"$stores")"
    check "aws ui: add from the owner page" '{"secret":"aws-ui-pk"}' \
      "$(uapi --data-urlencode name=aws-ui-pk --data-urlencode 'ref=aws:fixture/stripe#publishable_key' $ui/api/secret)"
    check "aws ui: saved as vp secret add would" "aws-ui-pk	aws:fixture/stripe#publishable_key" "$($vp secret list | grep '^aws-ui-pk')"

    ph=$($vp grant aws-openai --machine local --var AWS_OPENAI --host httpbin.org --path '/anything/awsopenai/*' 2>/dev/null | cut -d= -f2)
    ph2=$($vp grant aws-stripe --machine local --var AWS_STRIPE --host httpbin.org --path '/anything/awsstripe/*' 2>/dev/null | cut -d= -f2)
    check "aws proxy: iron-proxy's aws_sm source, by secret ID and JSON key" "2 1" \
      "$(grep -c 'type: aws_sm' .state/iron-proxy.yaml) $(grep -c 'json_key: "secret_key"' .state/iron-proxy.yaml)"
    check "aws proxy: the whole secret swapped for the placeholder" 'Bearer MOCK-aws-openai-"q"\x' "$(call POST https://httpbin.org/anything/awsopenai/v1 "$ph")"
    check "aws proxy: one JSON key swapped for the placeholder" "Bearer MOCK-aws-stripe-sk" "$(call POST https://httpbin.org/anything/awsstripe/v1 "$ph2")"
    $vp grant aws-stripe --machine local --var AWS_STRIPE_PT_KEY --mode passthrough >/dev/null 2>&1
    check "aws passthrough: the real value, read by the broker" "MOCK-aws-stripe-sk" \
      "$(echo 'AWS_STRIPE_PT_KEY passthrough' | $vp run --schema /dev/stdin -- printenv AWS_STRIPE_PT_KEY)"
    check "aws: no AWS value on the broker's disk or in its logs" "0" "$(grep -rlF --exclude-dir=bin MOCK-aws .state | wc -l)"
    revoke_smoke_local
    for s in aws-openai aws-stripe aws-ui-pk; do $vp secret rm $s >/dev/null; done

    python3 fakes/mock-github.py 18779 8 & amock=$!
    wait_until 5 port_up 18779
    gh() { VP_GITHUB_URL=http://127.0.0.1:18779 VP_GITHUB_API_URL=http://127.0.0.1:18779 "$@"; }
    gh $vp connect github gh-aws --client-id Iv1.mock --store aws >/dev/null 2>&1
    astore=$(store_of gh-aws); aid=${astore#aws:}
    check "aws oauth: oauth.tsv names an AWS secret, not a token" "aws:vp-oauth-gh-aws-" "${astore:0:20}"
    check "aws oauth: both tokens are in it, from one renewal" "ghu_mock_N ghr_mock_N" "$(awsval "$aid" | jq -r '"\(.credential) \(.refresh_token)"' | any_renewal)"
    check "aws oauth: tagged as vp's, and never listed" "gh-aws 0" \
      "$(awssm list-secrets | jq -r --arg n "$aid" '.SecretList[] | select(.Name == $n) | .Tags[] | select(.Key == "vp-oauth") | .Value') $($vp store list aws 2>/dev/null | grep -c vp-oauth)"
    check "aws oauth: the secret reads the credential key" "gh-aws	$astore#credential" "$($vp secret list | grep '^gh-aws	')"
    ph=$($vp grant gh-aws --machine local --host httpbin.org --path '/anything/ghaws/*' 2>/dev/null | cut -d= -f2)
    check "aws oauth: the proxy swaps the device-flow token from AWS" "Bearer ghu_mock_N" "$(call GET https://httpbin.org/anything/ghaws/user "$ph" | any_renewal)"
    aws_renewed() { [[ $(awsval "$aid" | jq -r .credential) =~ ^ghu_mock_([2-9]|[1-9][0-9])$ ]]; }
    wait_until 8 aws_renewed
    now_access=$(awsval "$aid" | jq -r .credential)
    check "aws oauth: vp serve renewed the token in AWS" "rotated" "$([[ $now_access =~ ^ghu_mock_([2-9]|[1-9][0-9])$ ]] && echo rotated || echo "$now_access")"
    check "aws oauth: the proxy swaps the renewed token (reload after the AWS write)" "renewed" \
      "$(got=$(call GET https://httpbin.org/anything/ghaws/user "$ph"); [[ $got =~ ^Bearer\ ghu_mock_([2-9]|[1-9][0-9])$ ]] && echo renewed || echo "$got")"
    gh $vp connect refresh gh-aws >/dev/null 2>&1
    check "aws oauth: the rotated refresh token was persisted (manual refresh works)" "0" "$?"
    if [[ $VP_AWS_SM_SERVER == mock ]]; then
      n=$(vplines)
      echo 9 >.fake-aws-sm/fail-writes
      out=$(gh $vp connect refresh gh-aws 2>&1)
      check "aws oauth outage: the renewal says where its tokens wait" "1" "$(grep -c 'wait in .state/oauth-pending/gh-aws until it takes them' <<<"$out")"
      logged 'gh-aws: saved the pending renewal to AWS Secrets Manager' "$n"
      check "aws oauth outage: vp serve writes them to AWS once it answers" "file gone refreshed" \
        "$([[ -e .state/oauth-pending/gh-aws ]] && echo 'file left' || echo 'file gone') $(gh $vp connect refresh gh-aws 2>&1 | grep -o refreshed)"
    else
      echo "SKIP  aws oauth outage: moto can't refuse writes on demand (VP_AWS_SM_SERVER=mock checks it)"
    fi
    n=$(vplines)
    mkdir -p .state/oauth-pending && printf 'ghu_mock_stale\tghr_mock_stale\tghr_mock_older\n' >.state/oauth-pending/gh-aws
    logged 'gh-aws: dropped a pending renewal' "$n"
    check "aws oauth outage: a stale pending renewal is dropped, AWS kept" "dropped live" \
      "$(tail -n +$((n + 1)) .state/vp.log | grep 'gh-aws: dropped a pending renewal' >/dev/null && echo dropped) $([[ $(awsval "$aid" | jq -r .credential) == ghu_mock_stale ]] && echo overwritten || echo live)"
    check "aws oauth: no OAuth token on the broker's disk" "0" "$(tokens_on_disk)"
    $vp revoke "$ph" >/dev/null
    $vp connect rm gh-aws >/dev/null 2>&1
    check "aws oauth: vp connect rm deletes the AWS secret" "1" "$(awssm get-secret-value --secret-id "$aid" 2>&1 | grep -c ResourceNotFoundException)"
    kill $amock
    exit $fail
  ) || fail=1
fi
