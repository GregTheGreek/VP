real_openai=$(cat .state/vault/mock-openai-key)
real_github=$(cat .state/vault/mock-github-token)
real_webhook=$(cat .state/vault/mock-webhook-secret)
vp=../target/release/vp
export VP_UI_URL=http://127.0.0.1:9095
export VP_TOKEN_FILE=$PWD/.state/machine-token
fail=0
VP_AWS_SM_SERVER=mock VP_VAULT_SERVER=openbao
[[ -f .state/stand-ins.env ]] && source .state/stand-ins.env
log_start=$(wc -l <.state/audit.log 2>/dev/null || echo 0)
mkdir -p .state/e2e
check_times=$PWD/.state/e2e/$VP_VAULT_SERVER.check-times.log

wait_until() {
  local deadline=$((SECONDS + $1))
  shift
  until "$@"; do
    ((SECONDS < deadline)) || return 1
    sleep 0.1
  done
}
port_up() { (exec 3<>/dev/tcp/127.0.0.1/"$1") 2>/dev/null; }
stop_unlocked() {
  python3 -I -c 'import fcntl, os, signal, subprocess, sys, time
f = open(sys.argv[1], "a")
fcntl.flock(f, fcntl.LOCK_EX)
os.kill(int(sys.argv[2]), signal.SIGSTOP)
while not subprocess.run(["ps", "-o", "stat=", "-p", sys.argv[2]], capture_output=True, text=True).stdout.strip().startswith("T"):
    time.sleep(0.01)' "$1" "$2"
}

call() {
  local out code body
  for _ in 1 2 3 4; do
    out=$($vp run -- curl -sS -X "$1" -H "Authorization: Bearer $3" -w '\n%{http_code}' "$2" 2>/dev/null)
    code=${out##*$'\n'}; body=${out%$'\n'*}
    [[ $code == 429 ]] || break
    sleep 3
  done
  if [[ $code == 200 ]]; then jq -r '(.received.Authorization | values | @base64d | @base64d)' <<<"$body"; else echo "HTTP $code"; fi
}
denial() {
  $vp run -- curl -s -X POST -H "Authorization: Bearer $2" -w '\n%{http_code}' "$1" |
    { out=$(cat); echo "${out##*$'\n'} $(jq -r .error <<<"${out%$'\n'*}" 2>/dev/null)"; }
}
denial_msg() {
  $vp run -- curl -s -X POST -H "Authorization: Bearer $2" "$1" | jq -r .message
}
connect_status() { $vp run -- curl -s -o /dev/null -w '%{http_connect}' "$1"; }
prun() { $vp run --schema /dev/null -- "$@"; }
events() {
  sleep 1
  $vp audit --grant "$1" | awk -F'\t' 'NR > 1 && $4 != "issued" && $4 != "revoked" && ($4 FS $5) != last {print $4; last = $4 FS $5}' | paste -sd' '
}
rules_id() { $vp audit --grant "$1" 2>/dev/null | awk -F'\t' 'NR == 2 {print $2}'; }
check() {
  echo "$EPOCHREALTIME $1" >>"$check_times"
  if [[ "$3" == "$2" ]]; then echo "PASS  $1"; else echo "FAIL  $1: expected '$2', got '$3'"; fail=1; fi
}
sudo_check() { if [[ ${VP_NO_SUDO:-} == 1 ]]; then echo "SKIP  $1 (VP_NO_SUDO=1: needs sudo)"; else check "$@"; fi; }
fake_vault_check() { if [[ ${VP_REAL_OP:-} == 1 ]]; then echo "SKIP  $1 (fake-op's items)"; else check "$@"; fi; }
seed_ids=$(for p in ph_fixture_openai_7f3a9c4e8b21d605 ph_fixture_github_2b81d4c7a90e3f16; do $vp audit --grant $p 2>/dev/null | awk -F'\t' 'NR == 2 {print $2}'; done | paste -sd' ')
revoke_smoke_local() {
  $vp list | awk -F'\t' -v keep="$seed_ids" 'BEGIN {n = split(keep, k, " "); for (i = 1; i <= n; i++) skip[k[i]] = 1}
    $2 == "local" && !($1 in skip) && $4 != "WEBHOOK_SECRET" && $8 !~ /^(revoked|expired)$/ {print $1}' |
    while read -r id; do $vp revoke "$id" >/dev/null; done
}
here=$PWD
url=https://httpbin.org/anything/openai/v1/chat
other_tok=''
from_other() {
  local proxy=http://127.0.0.1:8080 tok=${2-$other_tok}
  [[ -n $tok ]] && proxy=http://vp:$tok@127.0.0.1:8080
  local out
  for _ in 1 2 3 4; do
    out=$($vp run -- curl -s --interface 127.0.0.2 -x "$proxy" -X POST -H "Authorization: Bearer $1" -w '\n%{http_code}' $url)
    [[ ${out##*$'\n'} == 429 ]] || break
    sleep 3
  done
  echo "${out##*$'\n'} $(jq -r '.error // (.received.Authorization | values | @base64d | @base64d)' <<<"${out%$'\n'*}")"
}
enroll_other() {
  local code; code=$(grep -m1 -oE 'vpe_[0-9a-f]+')
  curl -s --interface 127.0.0.2 -X POST -H "Authorization: Bearer $code" http://127.0.0.1:9094/v1/enroll | awk -F'\t' '$1 == "token" {print $2}'
}
env_status() {
  local out; out=$(curl -s --interface "${2:-127.0.0.2}" ${1:+-H "Authorization: Bearer $1"} -w '\n%{http_code}' "http://127.0.0.1:9094/v1/env")
  echo "${out##*$'\n'} $(head -1 <<<"${out%$'\n'*}" | tr '\t' ' ' | cut -d' ' -f1-6)"
}
timeline() { $vp audit --grant "$1" | awk -F'\t' 'NR>1{print $4"@"$3}' | uniq | paste -sd' '; }
rotated() { ls "$1".[0-9]* | awk -F. '{print $NF "\t" $0}' | sort -k1,1nr | cut -f2; }
opread() { ${VP_OP:-op} read --no-newline "$1" 2>&1; }
store_of() { awk -F'\t' -v n="$1" '$1 == n {print $5}' .state/oauth.tsv; }
logged() { for _ in $(seq 30); do tail -n +"$(($2 + 1))" .state/vp.log | grep -- "$1" >/dev/null && return; sleep 0.5; done; return 1; }
vplines() { wc -l <.state/vp.log; }
bk_key=${XDG_CONFIG_HOME:-$HOME/.config}/vp/tests-backup.key
if [[ ! -f .state/backup.pub ]]; then mkdir -p "$(dirname "$bk_key")"; (umask 077; $vp backup init 2>/dev/null >"$bk_key"); fi
[[ -s $bk_key ]] || echo "SKIP  backup: .state/backup.pub belongs to another key than $bk_key"
restore_to() { VP_STATE=$1 VP_NO_RELOAD=1 $vp restore "$2" --key "$bk_key" 2>&1; }
catalog() {
  $vp run -- sh -c 'u=$VP_CATALOG; [ -n "$2" ] && u="http://vp:$2@${VP_CATALOG#*@}"; curl -s ${1:+--interface "$1"} -w "\n%{http_code}" "$u"' _ "$@" |
    { out=$(cat); echo "${out##*$'\n'}"; echo "${out%$'\n'*}"; }
}
row() { grep -F -x -- "$1" || echo "no row '$1'"; }
away() { (cd / && VP_CA="$here/.state/ca/ca.crt" "$here/$vp" "$@"); }
rules() { $vp list | awk -F'\t' -v id="$1" '$1 "" == id {print $7}'; }
aws_real_id=$(jq -r .AccessKeyId .state/vault/mock-aws-key)
aws_real_secret=$(jq -r .SecretAccessKey .state/vault/mock-aws-key)
aws_call() {
  local out
  for _ in 1 2 3; do
    out=$(prun curl -s -X "$1" --aws-sigv4 aws:amz:us-east-1:execute-api --user "$2:$3" -d 'Action=GetCallerIdentity' \
      'https://httpbin.org/anything/aws/?Version=2011-06-15' | python3 -I probes/sigv4-verify.py "${4:-$aws_real_secret}" 'Action=GetCallerIdentity' 2>&1)
    [[ $out == *Error* ]] || break
    sleep 3
  done
  echo "$out"
}
echo_url=https://postman-echo.com/post
ui=http://127.0.0.1:9095
ui_tok=$(cat .state/ui-token)
uapi() { curl -s -H "Authorization: Bearer $ui_tok" "$@"; }
ucode() { curl -s -o /dev/null -w '%{http_code}' "$@"; }
recent() { (( $1 >= before && $1 <= $(date +%s) )) && echo ok || echo "$1"; }
names_url=https://httpbin.org/anything/names/x
tokens_on_disk() { grep -rlF --exclude-dir=bin --exclude-dir=e2e -e ghu_mock_ -e ghr_mock_ "${1:-.state}" | wc -l; }
any_renewal() { sed -E 's/^ghu_mock_([0-9]+) ghr_mock_\1( |$)/ghu_mock_N ghr_mock_N\2/; s/^Bearer ghu_mock_[0-9]+$/Bearer ghu_mock_N/'; }
one_renewal() { local out; for _ in 1 2 3; do out=$("$@" | any_renewal); [[ $out == ghu_mock_N* ]] && break; done; echo "$out"; }
