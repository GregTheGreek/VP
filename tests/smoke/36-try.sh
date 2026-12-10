try_out() { env "$@" 2>&1; }
ref=try-smoke=op:op://fixture-mock/OpenAI/credential
check "try: refuses a broker on another computer" "1" \
  "$(try_out VP_BROKER=http://100.64.0.1:9094 $vp try $ref --host httpbin.org | grep -c 'not on this computer')"
if [[ -e /var/lib/vp ]]; then
  echo "SKIP  try: refuses where no broker is installed, whatever VP_STATE says (a broker is installed here)"
else
  check "try: refuses where no broker is installed, whatever VP_STATE says" "1 1" \
    "$(try_out $vp try $ref --host httpbin.org | grep -c 'no broker on this computer (/var/lib/vp is missing)') $(try_out VP_STATE="$PWD/.state" $vp try $ref --host httpbin.org | grep -c 'no broker on this computer (/var/lib/vp is missing)')"
fi
sudo_check "try: refuses to run as root, which reads the broker's keys" "1" \
  "$(try_out sudo -n $vp try $ref --host httpbin.org | grep -c 'not as root')"
check "try: a key file, a variable or no reference at all is refused before the broker is touched: only a password manager reference" "3" \
  "$(for a in try-smoke=file:/etc/hostname try-smoke=env:HOME ''; do try_out $vp try $a --host httpbin.org; done | grep -c 'reference in your password manager')"
if [[ ${VP_TRY_VM:-} == 1 ]]; then
  ./vm/try-vm.sh
  check "try: vp try on a fresh VM, then vp try move to a real broker (tests/vm/try-vm.sh)" "0" "$?"
else
  echo "SKIP  try: vp try on a fresh VM (VP_TRY_VM=1 runs tests/vm/try-vm.sh, which needs boxd)"
fi
