#!/usr/bin/env bash
end=$(($(date +%s) + $1))
cd ~/vp || exit 1
i=0
while (($(date +%s) < end - 3)); do
  rt=(curl node python)
  rt=${rt[i++ % 3]}
  case $rt in
    curl) cmd=(bash ~/soak/client.sh) ;;
    node) cmd=(node ~/soak/client.js) ;;
    python) cmd=(python3 ~/soak/client.py) ;;
  esac
  curl -sf -m 5 -o ~/soak/extra.env "$2" || : >~/soak/extra.env
  secs=$((end - $(date +%s)))
  ((secs > ${SOAK_SECONDS:-30})) && secs=${SOAK_SECONDS:-30}
  t0=$(date +%s%3N)
  (
    set -a
    . ~/soak/extra.env
    set +a
    SOAK_T0=$t0 SOAK_SECONDS=$secs exec ./vp run -- "${cmd[@]}"
  ) 2>>~/soak/vp-run.err
  rc=$?
  if ((rc != 0)); then
    echo "{\"t\":$t0,\"rt\":\"$rt\",\"run_failed\":$rc}" >>~/soak/results.jsonl
    sleep 2
  fi
done
