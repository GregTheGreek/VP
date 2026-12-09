#!/usr/bin/env bash
cd ~/vp/tests || exit 1
tick=$(getconf CLK_TCK)
proc() {
  local p=$1
  [[ -n $p && -d /proc/$p ]] || { printf '0\t0\t0\t0\t0'; return; }
  printf '%s\t%s\t%s\t%s\t%s' "$(awk '$1=="VmRSS:"{print $2}' /proc/$p/status)" "$(ls /proc/$p/fd | wc -l)" \
    "$(find /proc/$p/fd -lname 'socket:*' 2>/dev/null | wc -l)" "$(awk '$1=="Threads:"{print $2}' /proc/$p/status)" \
    "$(awk -v t="$tick" '{printf "%.1f", ($14+$15)/t}' /proc/$p/stat)"
}
size() { stat -c %s "$1" 2>/dev/null || echo 0; }
logsize() { cat "$1" "$1".[0-9]* 2>/dev/null | wc -c; }
printf 'time'
for p in proxy serve echo; do printf '\t%s_rss_kb\t%s_fds\t%s_sockets\t%s_threads\t%s_cpu_s' $p $p $p $p $p; done
printf '\taudit_log\tvp_log\techo_log\tevents_tsv\tgrants_rows\tconfig_bytes\tload1\tmem_avail_kb\n'
while :; do
  printf '%s' "$(date +%s)"
  for p in "$(pgrep -xo iron-proxy)" "$(pgrep -of 'release/vp serve')" "$(pgrep -of 'python3 echo.py')"; do printf '\t'; proc "$p"; done
  printf '\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$(logsize .state/audit.log)" "$(logsize .state/vp.log)" "$(size ~/soak/echo.log)" \
    "$(size .state/events.tsv)" "$(wc -l <.state/grants.tsv)" "$(size .state/iron-proxy.yaml)" \
    "$(cut -d' ' -f1 /proc/loadavg)" "$(awk '$1=="MemAvailable:"{print $2}' /proc/meminfo)"
  sleep "${INTERVAL:-30}"
done
