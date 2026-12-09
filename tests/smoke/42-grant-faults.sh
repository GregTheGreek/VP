[[ $EUID == 0 ]] && { echo "SKIP  grant faults (running as root: a read-only events.tsv would not refuse the append)"; return 0; }
fs=$(mktemp -d)
cp -a .state "$fs/s" && rm -rf "$fs/s/bin"
fvp() { VP_STATE=$fs/s VP_NO_RELOAD=1 VP_OUT=$fs/out.yaml $vp "$@"; }
fault_grant() { fvp grant mock-openai-key --machine local --host httpbin.org --path '/anything/names/*' --var "$1" "${@:2}" 2>&1; }
refused() { chmod 0400 "$fs/s/events.tsv"; "$@"; local rc=$?; chmod 0600 "$fs/s/events.tsv"; return $rc; }
rows_of() { awk -F'\t' -v v="$1" '$5 == v' "$fs/s/grants.tsv"; }
active_ids() { rows_of "$1" | awk -F'\t' '$11 == 0 {print $1}'; }
events_of() { awk -F'\t' -v id="$1" '$3 == id {print $2}' "$fs/s/events.tsv" | paste -sd,; }
unrecorded_authority() {
  local id n=0
  for id in $(active_ids "$1"); do [[ $(events_of "$id") == *issued* ]] || n=$((n + 1)); done
  echo "$n"
}
audit_events() { fvp audit --grant "$1" 2>&1 | awk -F'\t' 'NR > 1 {print $4}' | paste -sd,; }

refused fault_grant FAULT_ONE >"$fs/out"; rc=$?
check "grant faults: an issue whose audit append fails reports the failure" "1" "$rc"
check "grant faults: ...and leaves no grant behind without its issued record" "0" "$(unrecorded_authority FAULT_ONE)"

fault_grant FAULT_TWO >/dev/null
two=$(active_ids FAULT_TWO)
refused fault_grant FAULT_TWO >/dev/null
check "grant faults: a replacement whose audit append fails leaves the old grant the one active grant" "$two" "$(active_ids FAULT_TWO)"
check "grant faults: ...with its issued record" "issued" "$(events_of "$two")"

sleep 1
refused fvp revoke "$two" >/dev/null 2>&1; rc=$?
check "grant faults: a revoke whose audit append fails reports the failure and still revokes" "1 0" "$rc $(active_ids FAULT_TWO | wc -l)"
check "grant faults: the timeline still shows the revoke" "issued,revoked" "$(audit_events "$two")"
check "grant faults: ...and the proxy config is still rewritten to refuse the revoked grant" "1" "$(grep -c "(grant $two, machine local) was revoked" "$fs/out.yaml")"
sleep 2
fvp prune --older-than 1s >/dev/null
check "grant faults: pruning the row first records the revoke it was missing" "0 issued,revoked" "$(rows_of FAULT_TWO | wc -l) $(audit_events "$two")"

ph=ph_Fault_$(openssl rand -hex 12)
refused fault_grant FAULT_THREE --ttl 2s --placeholder "$ph" >/dev/null
had=$(rows_of FAULT_THREE | wc -l)
sleep 3
fvp prune --older-than 1s >/dev/null
rm -f "$fs/s/placeholders.issued"
fault_grant FAULT_THREE --placeholder "$ph" >"$fs/out"
check "grant faults: a placeholder that had authority is refused again after its end, its prune and the loss of the ledger" "safe" \
  "$(if ((had == 0)) || grep -q 'was already issued' "$fs/out"; then echo safe; else echo reused; fi)"

printf '1795726000.000000001\tissued\tdeadbeef\tlocal' >>"$fs/s/events.tsv"
check "grant faults: a torn last audit row doesn't stop the timeline" "0" "$(fvp audit >/dev/null 2>&1; echo $?)"
fault_grant FAULT_TORN >/dev/null
torn=$(active_ids FAULT_TORN)
check "grant faults: the next issue drops the torn row and records its own issued event" "issued 0 0" \
  "$(events_of "$torn") $(grep -c deadbeef "$fs/s/events.tsv") $(fvp audit >/dev/null 2>&1; echo $?)"
printf 'abcdef' >>"$fs/s/placeholders.issued"
fault_grant FAULT_TORN_LEDGER >/dev/null
ledger_hash=$(printf %s "$(rows_of FAULT_TORN_LEDGER | cut -f2)" | sha256sum | cut -c1-64)
check "grant faults: a torn placeholder ledger line is dropped, not glued to the next hash" "1 0" \
  "$(grep -cx "$ledger_hash" "$fs/s/placeholders.issued") $(grep -c abcdef "$fs/s/placeholders.issued")"

cc -shared -fPIC -o "$fs/trace.so" probes/syscall-trace.c -ldl
rm -f "$fs/trace.log"
LD_PRELOAD=$fs/trace.so VP_TRACE=$fs/trace.log fault_grant FAULT_ORDER >/dev/null
check "grant faults: placeholder ledger, then issued record, then the grants file and its directory are each fsynced in that order" \
  "fsync:placeholders.issued fsync:events.tsv fsync:grants.tmp rename:grants.tmp>grants.tsv fsync:s" \
  "$(awk '$1 == "fsync" && $2 ~ /(placeholders\.issued|events\.tsv|grants\.tmp|\/s)$/ {n = split($2, p, "/"); print "fsync:" p[n]}
          $1 == "rename" && $3 ~ /grants\.tsv$/ {print "rename:grants.tmp>grants.tsv"}' "$fs/trace.log" | paste -sd' ')"
ask_port=19103
ask_ctl=$fs/fail-rename
echo -1 >"$ask_ctl"
LD_PRELOAD=$fs/trace.so VP_FAIL_RENAME=asks.tsv VP_FAIL_RENAME_N=$ask_ctl VP_STATE=$fs/s VP_NO_RELOAD=1 VP_OUT=$fs/ask.yaml $vp serve --interval 3600 --ui 127.0.0.1:$ask_port 2>/dev/null &
ask_pid=$!
for _ in $(seq 50); do curl -s -o /dev/null http://127.0.0.1:$ask_port/ && break; sleep 0.1; done
ask_seed() { printf '%s\t%s\tlocal\toutside_rules\t\t\t%s\thttpbin.org\tGET\t/anything/faults\tpending\t0\t\t1\n' "$1" "$(date +%s)" "$2" >>"$fs/s/asks.tsv"; }
ask_row() { awk -F'\t' -v id="$1" -v c="$2" '$1 == id {print $c}' "$fs/s/asks.tsv"; }
ask_approve() { uapi -w '\n%{http_code}' -d "id=$1&action=approve&secret=mock-openai-key&host=httpbin.org&method=GET&path=${2:-/anything/faults}&ttl=1h" http://127.0.0.1:$ask_port/api/ask | tail -n 1; }
added_rules() { rows_of "$1" | awk -F'\t' '$16 != "" {n += split($16, a, ",")} END {print n + 0}'; }

ask_seed askfault1 ASK_FAULT_NEW
echo 0 >"$ask_ctl"
code=$(ask_approve askfault1)
check "ask faults: an approval whose ask record can't be saved is refused and grants nothing" "500 0 pending" \
  "$code $(active_ids ASK_FAULT_NEW | wc -l) $(ask_row askfault1 11)"
echo -1 >"$ask_ctl"
code=$(ask_approve askfault1)
check "ask faults: ...and approving again makes exactly one grant" "200 1 approved" \
  "$code $(active_ids ASK_FAULT_NEW | wc -l) $(ask_row askfault1 11)"

ask_seed askfault2 ASK_FAULT_DONE
echo 1 >"$ask_ctl"
code=$(ask_approve askfault2)
first=$(active_ids ASK_FAULT_DONE)
check "ask faults: an approval whose answer can't be recorded leaves one live grant and the ask pending" "500 1 pending" \
  "$code $(wc -l <<<"$first" | tr -d ' ') $(ask_row askfault2 11)"
check "ask faults: ...which is already in the proxy config" "yes" "$([[ $(grep -c "id: \"$first\"" "$fs/ask.yaml") -ge 1 ]] && echo yes)"
echo -1 >"$ask_ctl"
code=$(ask_approve askfault2)
check "ask faults: approving again finishes the same grant without making another" "200 $first approved $first" \
  "$code $(active_ids ASK_FAULT_DONE | paste -sd,) $(ask_row askfault2 11) $(ask_row askfault2 13)"

ask_decline() { uapi -w '\n%{http_code}' -d "id=$1&action=decline" http://127.0.0.1:$ask_port/api/ask | tail -n 1; }

ask_seed askfault4 ASK_FAULT_DECLINE
echo 1 >"$ask_ctl"
ask_approve askfault4 >/dev/null
half=$(active_ids ASK_FAULT_DECLINE)
echo -1 >"$ask_ctl"
code=$(ask_decline askfault4)
check "ask faults: declining an ask whose approval is half done is refused, so no declined ask holds a live grant" "409 $half pending" \
  "$code $(active_ids ASK_FAULT_DECLINE | paste -sd,) $(ask_row askfault4 11)"
code=$(ask_approve askfault4)
check "ask faults: ...and approving it again finishes the same grant" "200 $half approved" \
  "$code $(active_ids ASK_FAULT_DECLINE | paste -sd,) $(ask_row askfault4 11)"

ask_seed askfault5 ASK_FAULT_REVOKED
echo 1 >"$ask_ctl"
ask_approve askfault5 >/dev/null
echo -1 >"$ask_ctl"
fvp revoke "$(active_ids ASK_FAULT_REVOKED)" >/dev/null 2>&1
code=$(ask_decline askfault5)
check "ask faults: once the owner revokes the half-made grant, the ask can be declined" "200 0 declined" \
  "$code $(active_ids ASK_FAULT_REVOKED | wc -l | tr -d ' ') $(ask_row askfault5 11)"

ask_seed askfault6 ASK_FAULT_PLAIN
code=$(ask_decline askfault6)
check "ask faults: declining an ask nothing was done for still works and grants nothing" "200 0 declined" \
  "$code $(active_ids ASK_FAULT_PLAIN | wc -l | tr -d ' ') $(ask_row askfault6 11)"

fault_grant ASK_FAULT_WIDEN >/dev/null
ask_seed askfault3 ASK_FAULT_WIDEN
echo 1 >"$ask_ctl"
code=$(ask_approve askfault3)
check "ask faults: a widening whose answer can't be recorded adds its rule once and leaves the ask pending" "500 1 pending" \
  "$code $(added_rules ASK_FAULT_WIDEN) $(ask_row askfault3 11)"
echo -1 >"$ask_ctl"
code=$(ask_approve askfault3)
check "ask faults: approving again adds no second rule" "200 1 approved" \
  "$code $(added_rules ASK_FAULT_WIDEN) $(ask_row askfault3 11)"
fault_grant ASK_FAULT_WDECL >/dev/null
ask_seed askfault7 ASK_FAULT_WDECL
echo 1 >"$ask_ctl"
ask_approve askfault7 >/dev/null
echo -1 >"$ask_ctl"
code=$(ask_decline askfault7)
check "ask faults: a widening that is half done can't be declined either, and approving again adds no second rule" "409 1 pending" \
  "$code $(added_rules ASK_FAULT_WDECL) $(ask_row askfault7 11)"
code=$(ask_approve askfault7)
check "ask faults: ...it finishes with the one rule" "200 1 approved" \
  "$code $(added_rules ASK_FAULT_WDECL) $(ask_row askfault7 11)"
kill $ask_pid 2>/dev/null
dur=$fs/dur.log
cp -a "$fs/s" "$fs/d"
rm -f "$fs/d/events.tsv" "$fs/d/placeholders.issued" "$fs/d/grants.tsv" "$fs/d/asks.tsv"
dvp() { LD_PRELOAD=$fs/trace.so VP_TRACE=$dur VP_STATE=$fs/d VP_NO_RELOAD=1 VP_OUT=$fs/dur.yaml $vp "$@"; }
dvp grant mock-openai-key --machine local --host httpbin.org --path '/anything/names/*' --var DUR_ONE >/dev/null 2>&1
dvp grant mock-openai-key --machine local --host httpbin.org --path '/anything/names/*' --var DUR_ONE >/dev/null 2>&1
dur_id=$(awk -F'\t' '$5 == "DUR_ONE" && $11 == 0 {print $1}' "$fs/d/grants.tsv")
sleep 1
dvp revoke "$dur_id" >/dev/null 2>&1
sleep 2
dvp prune --older-than 1s >/dev/null 2>&1
dvp grant mock-openai-key --machine local --host httpbin.org --path '/anything/names/*' --var DUR_TWO >/dev/null 2>&1
LD_PRELOAD=$fs/trace.so VP_TRACE=$dur VP_STATE=$fs/d VP_NO_RELOAD=1 VP_OUT=$fs/dur.yaml $vp serve --interval 3600 --ui 127.0.0.1:19104 2>/dev/null &
dur_pid=$!
for _ in $(seq 50); do curl -s -o /dev/null http://127.0.0.1:19104/ && break; sleep 0.1; done
for i in 1 2; do
  printf 'durask%s\t%s\tlocal\toutside_rules\t\t\t%s\thttpbin.org\tGET\t/anything/faults\tpending\t0\t\t1\n' "$i" "$(date +%s)" "$([[ $i == 1 ]] && echo DUR_NEW || echo DUR_TWO)" >>"$fs/d/asks.tsv"
  uapi -d "id=durask$i&action=approve&secret=mock-openai-key&host=httpbin.org&method=GET&path=/anything/faults&ttl=1h" http://127.0.0.1:19104/api/ask >/dev/null
done
kill $dur_pid 2>/dev/null
durability_gaps() {
  awk '
    function dir(p) { sub(/\/[^\/]*$/, "", p); return p }
    function base(p) { sub(/^.*\//, "", p); return p }
    $1 == "create" { synced[$2] = 0; if ($2 !~ /\.tmp$/ && $2 ~ /\.tsv$|placeholders\.issued$/) { need_file[$2] = 1; need_dir[dir($2)] = 1; seen["create:" base($2)] = 1 } }
    $1 == "fsync" { synced[$2] = 1; delete need_file[$2]; delete need_dir[$2] }
    $1 == "rename" {
      if (!synced[$2]) print "renamed before its data was synced: " base($2) ">" base($3)
      synced[$2] = 0; need_dir[dir($3)] = 1; seen["rename:" base($3)] = 1
    }
    END {
      for (p in need_file) print "created and never synced: " base(p)
      for (d in need_dir) print "directory never synced after a create or rename: " base(d)
      for (k in seen) print "covered " k | "sort"
    }' "$1"
}
gaps=$(durability_gaps "$dur" | grep -v '^covered' | paste -sd';')
covered=$(durability_gaps "$dur" | awk '$1 == "covered" {print $2}' | paste -sd' ')
check "grant faults: every state file an issue, replace, revoke, prune and approved ask create or rename is synced, and its directory after" \
  "none|create:events.tsv create:placeholders.issued rename:asks.tsv rename:dur.yaml rename:grants.tsv" "${gaps:-none}|$covered"
rm -rf "$fs"
