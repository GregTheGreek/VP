#!/usr/bin/env bash
set -uo pipefail
cd "$(dirname "$0")"
source smoke/lib.sh

files=()
if (($#)); then
  for s in "$@"; do
    f=$(ls smoke/[0-9]*-"$s".sh 2>/dev/null | head -1)
    [[ -n $f ]] || { echo "unknown section $s; the sections are: $(ls smoke/[0-9]*.sh | sed 's|smoke/[0-9]*-||; s|\.sh$||' | paste -sd' ')" >&2; exit 2; }
    files+=("$f")
  done
  files=($(printf '%s\n' "${files[@]}" | sort -u))
else
  files=(smoke/[0-9]*.sh)
fi

for f in "${files[@]}"; do
  name=${f#smoke/[0-9][0-9]-}; name=${name%.sh}
  started=$SECONDS
  echo "$EPOCHREALTIME section $name starts" >>"$check_times"
  (
    source "$f"
    exit $((fail ? 3 : 0))
  )
  code=$?
  case $code in
    0) ;;
    3) fail=1 ;;
    *) echo "FAIL  section $name stopped early (exit $code)"; fail=1 ;;
  esac
  echo "      section $name: $((SECONDS - started)) s"
done
exit $fail
