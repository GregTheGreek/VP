#!/usr/bin/env bash
set -uo pipefail
cd "$(dirname "$0")"
secs=${1:-60}
shift $(($# > 0))
targets=("$@")
((${#targets[@]})) || targets=(refs listings json http names openapi iron-proxy iron-proxy-binding iron-proxy-placeholders iron-proxy-rules)
want() { [[ " ${targets[*]} " == *" $1 "* ]]; }
failed=()
mkdir -p artifacts
if want refs || want listings || want json || want http || want names || want openapi; then
  if [[ ${VP_FUZZ_PREBUILT:-} != 1 ]]; then bash ./build.sh >/dev/null || exit 1; fi
  [[ -x target/fuzz-vp ]] || { echo "missing prebuilt fuzz/target/fuzz-vp" >&2; exit 1; }
fi
if want iron-proxy || want iron-proxy-binding || want iron-proxy-placeholders || want iron-proxy-rules; then
  if [[ ${VP_FUZZ_PREBUILT:-} != 1 ]]; then ../iron-proxy/fuzz.sh build || exit 1; fi
fi
export VP_FUZZ_PREBUILT=1
run_target() {
  local t=$1 sub code
  if [[ $t == iron-proxy* ]]; then
    sub=${t#iron-proxy-}; [[ $sub == "$t" ]] && sub=swap
    echo "== iron-proxy $sub (${secs}s)"
    ../iron-proxy/fuzz.sh "$secs" "" "$sub" >/tmp/vp-fuzz-$t.log 2>&1
    code=$?
    tail -n 6 /tmp/vp-fuzz-$t.log
  else
    mkdir -p corpus/$t
    echo "== $t (${secs}s)"
    VP_FUZZ=$t ASAN_OPTIONS="${ASAN_OPTIONS:+$ASAN_OPTIONS:}detect_odr_violation=0" target/fuzz-vp corpus/$t -max_total_time="$secs" -artifact_prefix=artifacts/$t- >/tmp/vp-fuzz-$t.log 2>&1
    code=$?
    grep -E '^Done|panicked|SUMMARY|Test unit written' -A1 /tmp/vp-fuzz-$t.log | head -8
  fi
  return $code
}
jobs=${VP_FUZZ_JOBS:-1}
if ((jobs > 1)); then
  results=$(mktemp -d)
  trap 'rm -rf "$results"' EXIT
  running=0
  for t in "${targets[@]}"; do
    (run_target "$t" >"$results/$t.out" 2>&1; echo $? >"$results/$t.code") &
    ((++running < jobs)) || { wait -n; ((running--)); }
  done
  wait
  for t in "${targets[@]}"; do
    cat "$results/$t.out"
    [[ $(cat "$results/$t.code") == 0 ]] || failed+=("$t")
  done
else
  for t in "${targets[@]}"; do
    run_target "$t" || failed+=("$t")
  done
fi
if ((${#failed[@]})); then
  echo "FAILED: ${failed[*]} (inputs in fuzz/artifacts/ and iron-proxy/fuzz/corpus/)"
  exit 1
fi
echo "${targets[*]}: ${secs}s each, no failure"
