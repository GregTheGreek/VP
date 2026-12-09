#!/usr/bin/env bash
set -uo pipefail
cd "$(dirname "$0")"

profiles=() sections=()
for a in "$@"; do
  case $a in
    openbao | hashicorp) profiles+=("$a") ;;
    *) ls smoke/[0-9]*-"$a".sh >/dev/null 2>&1 || { echo "unknown profile or section $a: profiles are openbao and hashicorp; sections are $(ls smoke/[0-9]*.sh | sed 's|smoke/[0-9]*-||; s|\.sh$||' | paste -sd' ')" >&2; exit 2; }
       sections+=("$a") ;;
  esac
done
((${#profiles[@]})) || profiles=(openbao hashicorp)

stop_broker() {
  kill -CONT -- -"$1" 2>/dev/null
  kill -TERM -- -"$1" 2>/dev/null
  for _ in $(seq 50); do kill -0 "$1" 2>/dev/null || break; sleep 0.2; done
  kill -KILL -- -"$1" 2>/dev/null
  if [[ -f .state/kit.pids ]]; then
    while read -r p; do kill -KILL -- -"$p" 2>/dev/null; done <.state/kit.pids
    rm -f .state/kit.pids
  fi
  rm -f .state/bao.pid .state/aws-sm.pid
}
broker='' smoke=''
trap '[[ -n $smoke ]] && kill -KILL -- -"$smoke" 2>/dev/null; [[ -n $broker ]] && stop_broker "$broker"; exit 130' INT TERM

if [[ ${VP_E2E_WORKER:-} != 1 ]]; then
  mkdir -p .state/e2e
  exec 8>.state/e2e/run.lock
  flock -n 8 || { echo "another e2e run owns this checkout" >&2; exit 2; }
  find .state/e2e -maxdepth 1 -name '*.log' -delete
  rm -rf .state/e2e/workers
  [[ -d .state ]] && find .state -mindepth 1 -maxdepth 1 ! -name bin ! -name ca ! -name upstream ! -name e2e -exec rm -rf {} +
  rm -rf .fake-op .fake-bws .fake-aws-sm .fake-stores
  started=$SECONDS
  ./setup.sh || { echo "setup.sh failed" >&2; exit 1; }
  echo "setup: $((SECONDS - started)) s"
fi
mkdir -p .state/e2e
if [[ ${VP_E2E_WORKER:-} != 1 && ${VP_E2E_JOBS:-16} != 1 && ${VP_NO_SUDO:-} == 1 && ${VP_REAL_OP:-} != 1 && ${VP_REAL_BWS:-} != 1 ]]; then
  if command -v slirp4netns >/dev/null && command -v ip >/dev/null && [[ -r /dev/net/tun && -w /dev/net/tun ]] && unshare -Urnm true 2>/dev/null; then
    exec python3 ./parallel.py "$(IFS=,; echo "${profiles[*]}")" "${sections[@]}"
  fi
  echo "parallel e2e unavailable: need slirp4netns, ip, writable /dev/net/tun and unprivileged user namespaces; using serial coverage" >&2
fi
if [[ ${VP_E2E_NAMESPACED:-} != 1 ]]; then
  mkdir -p "$HOME/.cache/vp"
  exec 9>"$HOME/.cache/vp/host-e2e.lock"
  flock -w 30 9 || { echo "host e2e lock busy after 30s: $HOME/.cache/vp/host-e2e.lock" >&2; exit 2; }
fi
for port in 8080 8790 9092 9094 9095 18200 18777 18778 18779 18790 18795 28943 29190 29192 29194 38943 39194; do
  if (exec 3<>/dev/tcp/127.0.0.1/$port) 2>/dev/null; then
    echo "port $port is in use: stop what holds it first, a running broker (amp orb service stop broker, or Ctrl-C ./start.sh) or a mock left by an interrupted run (ss -ltnp \"sport = :$port\")" >&2
    exit 2
  fi
done
summary=() failed=0
for p in "${profiles[@]}"; do
  run=("${sections[@]}")
  if [[ $p != "${profiles[0]}" ]]; then
    run=()
    for s in "${sections[@]}"; do
      case $s in aws-store | vault | store-switch) run+=("$s") ;; esac
    done
    ((${#sections[@]})) || run=(aws-store vault store-switch)
    ((${#run[@]})) || continue
  fi
  [[ " ${run[*]} " == *" leak "* || ${#run[@]} == 0 ]] || run+=(leak)
  case $p in
    openbao) env=(VP_VAULT_SERVER=openbao VP_AWS_SM_SERVER=mock) ;;
    hashicorp) env=(VP_VAULT_SERVER=hashicorp VP_AWS_SM_SERVER=moto) ;;
  esac
  log=.state/e2e/$p.log
  echo "== $p: ${env[*]}"
  env "${env[@]}" setsid ./start.sh >".state/e2e/$p.broker.log" 2>&1 8>&- 9>&- &
  broker=$!
  up=
  for _ in $(seq 600); do
    curl -s -o /dev/null http://127.0.0.1:9095/ && curl -s -o /dev/null http://127.0.0.1:9092/ && { up=1; break; }
    kill -0 $broker 2>/dev/null || break
    sleep 0.2
  done
  if [[ $up ]]; then
    setsid ./smoke.sh "${run[@]}" >"$log" 2>&1 8>&- 9>&- &
    smoke=$!
    wait "$smoke"
    code=$?
    smoke=''
  else
    echo "FAIL  the broker didn't start; see .state/e2e/$p.broker.log" >"$log"
    code=1
  fi
  stop_broker "$broker"
  broker=''
  pass=$(grep -c '^PASS' "$log") fails=$(grep -c '^FAIL' "$log") skips=$(grep -c '^SKIP' "$log")
  ((code == 0 && fails == 0)) || { failed=1; grep '^FAIL' "$log"; }
  summary+=("$p: $pass passed, $fails failed, $skips skipped (log: tests/$log)")
  slowest=$(sed -n 's/^ *section //p' "$log" | sort -t: -k2 -rn | head -8 | paste -sd, - | sed 's/,/, /g')
  [[ -z $slowest ]] || summary+=("$p slowest sections: $slowest")
done
echo
printf '%s\n' "${summary[@]}"
exit $failed
