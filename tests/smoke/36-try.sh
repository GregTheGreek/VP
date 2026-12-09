try_out() { env TRY_SMOKE_KEY=sk-try-smoke-not-real "$@" 2>&1; }
check "try: refuses a broker on another computer" "1" \
  "$(try_out VP_BROKER=http://100.64.0.1:9094 $vp try try-smoke=env:TRY_SMOKE_KEY --host httpbin.org | grep -c 'not on this computer')"
if [[ -e /var/lib/vp ]]; then
  echo "SKIP  try: refuses where no broker is installed, whatever VP_STATE says (a broker is installed here)"
else
  check "try: refuses where no broker is installed, whatever VP_STATE says" "1 1" \
    "$(try_out $vp try try-smoke=env:TRY_SMOKE_KEY --host httpbin.org | grep -c 'no broker on this computer (/var/lib/vp is missing)') $(try_out VP_STATE="$PWD/.state" $vp try try-smoke=env:TRY_SMOKE_KEY --host httpbin.org | grep -c 'no broker on this computer (/var/lib/vp is missing)')"
fi
sudo_check "try: refuses to run as root, which reads the broker's keys" "1" \
  "$(try_out sudo -n env TRY_SMOKE_KEY=x $vp try try-smoke=env:TRY_SMOKE_KEY --host httpbin.org | grep -c 'not as root')"
: >.state/try-empty.key
check "try: an empty key file, an unset variable or a password manager reference is refused before the broker is touched" "1 1 1" \
  "$(try_out $vp try try-smoke=file:.state/try-empty.key --host httpbin.org | grep -c 'is empty: nothing saved') $(try_out env -u TRY_UNSET $vp try try-smoke=env:TRY_UNSET --host httpbin.org | grep -c 'is not set') $(try_out $vp try op:op://vault/item/field | grep -c 'starts from file:PATH or env:VAR')"
rm -f .state/try-empty.key
check "try: no output of a refused try carries the key" "0" \
  "$(for b in http://100.64.0.1:9094 http://127.0.0.1:9094; do try_out VP_BROKER=$b $vp try try-smoke=env:TRY_SMOKE_KEY --host httpbin.org; done | grep -c sk-try-smoke-not-real)"
if [[ ${VP_TRY_VM:-} == 1 ]]; then
  ./vm/try-vm.sh
  check "try: vp try on a fresh VM, then vp try move to a real broker (tests/vm/try-vm.sh)" "0" "$?"
else
  echo "SKIP  try: vp try on a fresh VM (VP_TRY_VM=1 runs tests/vm/try-vm.sh, which needs boxd)"
fi
