#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
IRON_MANAGEMENT_API_KEY=$(cat .state/mgmt-token)
export IRON_MANAGEMENT_API_KEY
vp=../target/release/vp
export VP_UI_URL=${VP_UI_URL:-http://${VP_UI_LISTEN:-127.0.0.1:9095}}

VP_NO_RELOAD=1 $vp apply
if [[ "${VP_REAL_OP:-}" != 1 ]]; then
  unset OP_SERVICE_ACCOUNT_TOKEN
  export VP_OP=./fakes/fake-op VP_OP_VAULT=fixture-mock
fi
if [[ "${VP_REAL_VAULT:-}" != 1 ]]; then
  [[ -f .state/bao.pid ]] && kill "$(cat .state/bao.pid)" 2>/dev/null && sleep 0.5
  export VAULT_ADDR=http://127.0.0.1:18200 VAULT_TOKEN=$(cat .state/bao-token) VP_VAULT_MOUNT=secret
  unset VAULT_NAMESPACE
  rm -f .state/bao-audit.log
  case "${VP_VAULT_SERVER:-openbao}" in
    openbao)
      cli=.state/bin/bao label=OpenBao
      printf 'audit "file" "smoke" {\n  options {\n    file_path = "%s"\n  }\n}\n' "$PWD/.state/bao-audit.log" >.state/bao.hcl
      BAO_DEV_ROOT_TOKEN_ID="$VAULT_TOKEN" $cli server -dev -config=.state/bao.hcl -dev-listen-address=127.0.0.1:18200 >.state/bao.log 2>&1 & ;;
    hashicorp)
      cli=.state/bin/vault label="HashiCorp Vault"
      VAULT_DEV_ROOT_TOKEN_ID="$VAULT_TOKEN" $cli server -dev -dev-listen-address=127.0.0.1:18200 >.state/bao.log 2>&1 & ;;
    *) echo "VP_VAULT_SERVER must be openbao or hashicorp" >&2; exit 1 ;;
  esac
  echo $! >.state/bao.pid
  for _ in $(seq 50); do curl -sf "$VAULT_ADDR/v1/sys/health" >/dev/null && break; sleep 0.1; done
  [[ $cli == */vault ]] && $cli audit enable file file_path="$PWD/.state/bao-audit.log" >/dev/null
  $cli kv put -mount=secret fixture/openai api_key="MOCK-bao-openai-$(openssl rand -hex 8)" org=MOCK-bao-org >/dev/null
  $cli kv put -mount=secret fixture/team/stripe secret_key="MOCK-bao-stripe-$(openssl rand -hex 8)" >/dev/null
  printf 'export VAULT_ADDR=%q VAULT_TOKEN=%q VP_VAULT_MOUNT=secret VAULT_CLI=%q VAULT_LABEL=%q\n' "$VAULT_ADDR" "$VAULT_TOKEN" "$cli" "$label" >.state/bao.env
fi
[[ -f .state/aws-sm.pid ]] && kill "$(cat .state/aws-sm.pid)" 2>/dev/null && sleep 0.5
source ./fakes/mock-aws-sm.env
case "${VP_AWS_SM_SERVER:-mock}" in
  mock) python3 fakes/mock-aws-sm.py 18790 2>/dev/null & ;;
  moto) uvx --from 'moto[server]==5.2.5' moto_server -H 127.0.0.1 -p 18790 >.state/moto.log 2>&1 & ;;
  *) echo "VP_AWS_SM_SERVER must be mock or moto" >&2; exit 1 ;;
esac
echo $! >.state/aws-sm.pid
for _ in $(seq 300); do curl -s -o /dev/null http://127.0.0.1:18790/ && break; sleep 0.1; done
if [[ ${VP_AWS_SM_SERVER:-} == moto ]]; then
  sm() { $VP_AWS secretsmanager "$@" >/dev/null; }
  sm create-secret --name fixture/openai --secret-string 'MOCK-aws-openai-"q"\x'
  sm create-secret --name fixture/stripe --tags Key=team,Value=payments \
    --secret-string '{"secret_key": "MOCK-aws-stripe-sk", "publishable_key": "pk_MOCK-aws-stripe-\u00e9"}'
  sm create-secret --name fixture/nested --secret-string '{"db": {"password": "MOCK-aws-nested"}, "port": 5432}'
  sm create-secret --name fixture/cert --secret-binary fileb://<(printf MOCK-aws-cert)
fi
printf 'VP_AWS_SM_SERVER=%q VP_VAULT_SERVER=%q\n' "${VP_AWS_SM_SERVER:-mock}" "${VP_VAULT_SERVER:-openbao}" >.state/stand-ins.env
if [[ "${VP_REAL_BWS:-}" != 1 ]]; then
  export BWS_ACCESS_TOKEN=0.fake-bws-machine-account BWS_CLI=$PWD/fakes/fake-bws VP_BWS=$PWD/fakes/fake-bws
  export VP_BWS_PROJECT=5f1c0a8e-1d2b-4c3d-8e4f-5a6b7c8d9e0f
fi
mkdir -p .fake-stores/a .fake-stores/b
export VP_FAKE_STORE_A=$PWD/.fake-stores/a VP_FAKE_STORE_B=$PWD/.fake-stores/b
export VP_TAILSCALE=${VP_TAILSCALE:-./fakes/fake-tailscale}
export VP_CHATGPT_ISSUER=${VP_CHATGPT_ISSUER:-http://127.0.0.1:18795}
$vp serve --listen "${VP_RUN_LISTEN:-127.0.0.1:9094}" \
  --ui "${VP_UI_LISTEN:-127.0.0.1:9095}" 2>&1 | $vp log .state/vp.log &
[[ -f .state/upstream.pid ]] && kill "$(cat .state/upstream.pid)" 2>/dev/null && sleep 0.2
python3 -I fakes/upstream.py 18781 .state/upstream/leaf.crt .state/upstream/leaf.key 2>.state/upstream.log &
echo $! >.state/upstream.pid
for _ in $(seq 50); do (exec 3<>/dev/tcp/127.0.0.1/18781) 2>/dev/null && break; sleep 0.1; done
export HTTPS_PROXY=http://127.0.0.1:18781 HTTP_PROXY=http://127.0.0.1:18781 NO_PROXY=localhost,127.0.0.1
export SSL_CERT_FILE=$PWD/.state/upstream/trust.pem
export IRON_PROXY_UPSTREAM_DENY_CIDRS=169.254.169.254/32,fd00:ec2::254/128,fd20:ce::254/128
exec .state/bin/iron-proxy -config .state/iron-proxy.yaml 2>&1 | $vp log .state/audit.log
