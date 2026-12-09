#!/usr/bin/env bash
out=~/soak/results.jsonl
ms() { date +%s%3N; }
echo "{\"t\":$(ms),\"rt\":\"curl\",\"start_ms\":$(($(ms) - SOAK_T0))}" >>"$out"
plan=()
for k in $(compgen -e | sort); do
  [[ $k =~ ^((STOLEN|REPLAY)_)?(SOAK_[AX]_[A-Za-z0-9_]+)$ ]] || continue
  via=${BASH_REMATCH[2],,}
  plan+=("${via:-soak} ${BASH_REMATCH[3]} $k")
done
own=()
for p in "${plan[@]}"; do [[ $p == soak* ]] && own+=("$p"); done
body=$(mktemp)
send() {
  local h="Authorization: Bearer ${!3}" t st code err got data=()
  [[ $4 == POST ]] && data=(-d x)
  [[ $2 == SOAK_X_* ]] && h="X-Api-Key: ${!3}"
  t=$(ms)
  local rid
  rid=$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n')
  st=$(curl -s -o "$body" -w '%{http_code}' -m 20 -X "$4" "${data[@]}" -H "$h" "https://echo.soak.test/soak/$2/curl/$1/$rid")
  code=$?
  err=$(grep -o '"error": *"[^"]*"' "$body" | cut -d'"' -f4)
  got=$(grep -o '"got": *"[^"]*"' "$body" | cut -d'"' -f4)
  ((code != 0)) && { st=0; err="curl_exit_$code"; }
  echo "{\"t\":$t,\"rt\":\"curl\",\"via\":\"$1\",\"var\":\"$2\",\"st\":${st:-0},\"err\":\"$err\",\"got\":\"$got\",\"ph\":\"${!3}\",\"rid\":\"$rid\",\"ms\":$(($(ms) - t))}" >>"$out"
}
end=$(($(date +%s) + ${SOAK_SECONDS:-30}))
tick=0
while (($(date +%s) < end)); do
  start=$(ms)
  for p in "${plan[@]}"; do send $p GET; done
  if ((tick % 5 == 0 && ${#own[@]})); then set -- ${own[tick % ${#own[@]}]}; send post "$2" "$3" POST; fi
  tick=$((tick + 1))
  left=$((${SOAK_INTERVAL:-1} * 1000 - ($(ms) - start)))
  ((left > 0)) && sleep "$((left / 1000)).$(printf %03d $((left % 1000)))"
done
rm -f "$body"
