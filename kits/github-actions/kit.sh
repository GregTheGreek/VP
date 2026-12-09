#!/usr/bin/env bash
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
home=${VP_KIT_HOME:-${RUNNER_TEMP:-/tmp}/vp-kit-${GITHUB_RUN_ID:-0}-${GITHUB_JOB:-job}}
vp=$home/bin/vp

abandon() {
  trap '' INT TERM HUP
  [[ -s $home/token && -x $vp ]] && "$vp" leave
  stop
  exit 143
}

start() {
  local code=${INPUT_KEY:-${INPUT_CODE:-}}
  unset INPUT_KEY INPUT_CODE
  trap abandon INT TERM HUP
  [[ -n ${INPUT_BROKER:-} && -n $code ]] || { echo "::error::vp: the broker input and a key (or code) input are required"; return 1; }
  [[ -n ${GITHUB_STATE:-} ]] && echo "home=$home" >>"$GITHUB_STATE"
  echo "::add-mask::$code"
  rm -rf "$home" && mkdir -p "$home" && chmod 700 "$home"
  VP_BROKER=$INPUT_BROKER VP_PIN=${INPUT_PIN:-} VP_ENROLL=$code VP_ENROLL_AFTER=${INPUT_TTL:-6h} VP_HOME=$home VP_TOKEN_FILE=$home/token "$here/../install-user.sh" || return 1
  echo "::add-mask::$(cat "$home/token")"
  if [[ -n ${GITHUB_STATE:-} ]]; then
    printf 'broker=%s\npin=%s\ntoken=%s\nca=%s\n' "$INPUT_BROKER" "${INPUT_PIN:-}" "$(cat "$home/token")" "$(base64 -w0 "$home/ca.crt")" >>"$GITHUB_STATE"
  fi
  "$vp" leave --after "${INPUT_TTL:-6h}" || { echo "::error::vp: could not set this runner's deadline on the broker"; return 1; }
  setsid "$vp" up --env "$home/env" >"$home/up.log" 2>&1 </dev/null &
  echo $! >"$home/up.pid"
  for _ in $(seq 100); do [[ -s $home/env ]] && break; sleep 0.1; done
  [[ -s $home/env ]] || { echo "::error::vp up did not start: $(cat "$home/up.log")"; return 1; }
  local k v
  while IFS= read -r line; do
    k=${line#export }; k=${k%%=*}
    v=$(bash -c ". \"$home/env\"; printf %s \"\${$k}\"")
    [[ $k == GITHUB_* ]] && k=GH_${k#GITHUB_}
    [[ -n ${GITHUB_ENV:-} ]] && printf '%s=%s\n' "$k" "$v" >>"$GITHUB_ENV"
  done < <(grep '^export ' "$home/env")
  if [[ -n ${GITHUB_ENV:-} ]]; then
    printf '. <(sed "s/^export GITHUB_/export GH_/" %q)\n' "$home/env" >"$home/bash-env"
    printf 'BASH_ENV=%s\nVP_ENV_FILE=%s\n' "$home/bash-env" "$home/env" >>"$GITHUB_ENV"
  fi
  [[ -n ${GITHUB_PATH:-} ]] && echo "$home/bin" >>"$GITHUB_PATH"
  echo "vp: this job runs as a vp machine until it ends; later steps get its placeholders"
}

stop() {
  local h=${STATE_home:-$home}
  [[ -d $h ]] || return 0
  [[ -f $h/up.pid ]] && kill -- -"$(cat "$h/up.pid")" 2>/dev/null
  rm -rf "$h"
}

case ${1:-} in
  start) start ;;
  stop) stop ;;
  *) echo "usage: kit.sh start|stop" >&2; exit 2 ;;
esac
