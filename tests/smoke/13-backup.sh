bk=$(mktemp -d)
if [[ -s $bk_key ]]; then
  [[ -e .state/audit.log.99 ]] || { echo '{"msg":"rotated"}' >.state/audit.log.99; made_rotated=1; }
  $vp backup "$bk/full.vpbak" 2>/dev/null
  [[ -n ${made_rotated:-} ]] && rm -f .state/audit.log.99
  check "backup: no real value or placeholder in the file" "0" \
    "$(grep -caF -e "$real_openai" -e "$real_github" -e "$real_webhook" -e ph_fixture_ -e "$(cat .state/mgmt-token)" "$bk/full.vpbak")"
  restore_to "$bk/full" "$bk/full.vpbak" >/dev/null
  check "backup: restored state is identical (grants, machines, events, OAuth, vault, CA)" "" \
    "$(diff -r --exclude=bin --exclude='*.log' --exclude='*.log.[0-9]*' --exclude=iron-proxy.yaml --exclude=.lock --exclude=backup.status .state "$bk/full" 2>&1)"
  check "backup: rotated proxy logs left out, events.tsv whole" "0 same" \
    "$(ls "$bk/full" | grep -c '\.log\.[0-9]') $(cmp -s "$bk/full/events.tsv" <(head -c "$(wc -c <"$bk/full/events.tsv")" .state/events.tsv) && echo same)"
  check "backup: proxy log restored up to the backup" "same" \
    "$(cmp -s "$bk/full/audit.log" <(head -c "$(wc -c <"$bk/full/audit.log")" .state/audit.log) && echo same)"
  check "backup: restore refuses a state directory in use without --force" "1" \
    "$(restore_to "$bk/full" "$bk/full.vpbak" | grep -c 'already holds a broker')"
  check "backup: post-quantum, sealed to an X-Wing public key; the broker holds no backup private key" "vp-backup-xwing 1 no" \
    "$(head -1 "$bk/full.vpbak") $(grep -rlqF "$(cut -d: -f2 "$bk_key")" .state && echo yes || echo no)"
  VP_STATE=$bk/other $vp backup init >"$bk/other.key" 2>/dev/null
  check "backup: the wrong key can't restore it" "1" \
    "$(VP_STATE=$bk/x VP_NO_RELOAD=1 $vp restore "$bk/full.vpbak" --key "$bk/other.key" 2>&1 | grep -c 'cannot decrypt')"
  mkdir -p .fake-stores/a/smoke-backup && cp "$bk_key" .fake-stores/a/smoke-backup/key
  check "backup: restore reads the key from a password manager reference" "1" \
    "$(VP_FAKE_STORE_A=$PWD/.fake-stores/a VP_STATE=$bk/fromstore VP_NO_RELOAD=1 $vp restore "$bk/full.vpbak" --key fakea:smoke-backup/key 2>&1 | grep -c '^restored')"
  rm -rf .fake-stores/a/smoke-backup "$bk/fromstore"
  mkdir -p "$bk/legacy" && printf 'smoke-old\top:op://fixture-mock/OpenAI/credential\n' >"$bk/legacy/secrets.tsv"
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -keyout "$bk/legacy.pem" -out "$bk/legacy/backup.crt" -subj '/CN=vp backup' -days 1 2>/dev/null
  VP_STATE=$bk/legacy $vp backup "$bk/legacy.vpbak" 2>/dev/null
  check "backup: a broker still on the old P-256 key keeps backing up, says so, and restores with the old key" "1 1" \
    "$(VP_STATE=$bk/legacy $vp check 2>&1 | grep -c 'backups use the old P-256 key') $(VP_STATE=$bk/legacy-r VP_NO_RELOAD=1 $vp restore "$bk/legacy.vpbak" --key "$bk/legacy.pem" 2>&1 | grep -c '^restored')"
  VP_STATE=$bk/legacy $vp backup init >"$bk/legacy.key" 2>/dev/null
  VP_STATE=$bk/legacy $vp backup "$bk/rekeyed.vpbak" 2>/dev/null
  check "backup: vp backup init replaces the old key; new backups need the new key" "no yes vp-backup-xwing 1 1" \
    "$([[ -e $bk/legacy/backup.crt ]] && echo yes || echo no) $([[ -e $bk/legacy/backup.pub ]] && echo yes || echo no) $(head -1 "$bk/rekeyed.vpbak") $(VP_STATE=$bk/rekeyed-r VP_NO_RELOAD=1 $vp restore "$bk/rekeyed.vpbak" --key "$bk/legacy.key" 2>&1 | grep -c '^restored')"
  cp "$bk/full.vpbak" "$bk/tampered.vpbak"
  flipped=$(( $(od -An -tu1 -j4000 -N1 "$bk/full.vpbak") ^ 1 ))
  printf "\\$(printf %03o "$flipped")" | dd of="$bk/tampered.vpbak" bs=1 seek=4000 conv=notrunc 2>/dev/null
  check "backup: a changed file fails to restore, nothing written" "1 no state" \
    "$(restore_to "$bk/t" "$bk/tampered.vpbak" | grep -c 'cannot decrypt') $([[ -e $bk/t ]] && echo state || echo no state)"
  ( for _ in $(seq 15); do
      p=$($vp grant mock-openai-key --machine local --var SMOKE_BK --host httpbin.org 2>/dev/null | cut -d= -f2)
      $vp revoke "$p" >/dev/null 2>&1
    done ) & writer=$!
  taken=0 torn=0
  while kill -0 $writer 2>/dev/null; do
    $vp backup "$bk/c.vpbak" 2>/dev/null && rm -rf "$bk/c" && restore_to "$bk/c" "$bk/c.vpbak" >/dev/null || continue
    taken=$((taken + 1))
    torn=$((torn + $(awk -F'\t' 'FNR == NR {ev[$3 " " $2] = 1; next}
      $5 == "SMOKE_BK" && (!ev[$1 " issued"] || ($11 != "0" && !ev[$1 " revoked"])) {n++} END {print n + 0}' "$bk/c/events.tsv" "$bk/c/grants.tsv")))
  done
  check "backup: $taken backups taken during 15 grants and revokes, none torn (every grant in a backup has its events)" "0" "$torn"
fi
rm -rf "$bk"
if [[ -f $bk_key && $EUID != 0 ]]; then
  rf=$(mktemp -d)
  fvp() { VP_STATE=$rf/s VP_NO_RELOAD=1 VP_OUT=$rf/out.yaml $vp "$@"; }
  fresh() { rm -rf "$rf/s" "$rf"/s.*; cp -a .state "$rf/s"; rm -rf "$rf/s/bin"; mkdir -p "$rf/s/bin"; echo marker >"$rf/s/bin/marker"; }
  hashed() { grep -cx "$(printf %s "$1" | sha256sum | cut -c1-64)" "$2"; }
  asides() { ls -d "$rf"/s.pre-restore-* 2>/dev/null | wc -l; }
  fresh
  fvp backup "$rf/old.vpbak" 2>/dev/null
  chmod 0400 "$rf/s/placeholders.issued"; fvp backup "$rf/readonly.vpbak" 2>/dev/null; chmod 0600 "$rf/s/placeholders.issued"
  late=ph_Smoke_bkcarry_$(openssl rand -hex 12)
  fvp grant mock-openai-key --machine local --host httpbin.org --var SMOKE_BK_CARRY --placeholder "$late" >/dev/null 2>&1
  before=$(asides)
  fvp restore "$rf/readonly.vpbak" --key "$bk_key" --force >"$rf/out" 2>&1; rc=$?
  check "backup: a forced restore that can't record the carried placeholders fails and changes nothing" "1 1 0 0" \
    "$rc $(hashed "$late" "$rf/s/placeholders.issued") $(( $(asides) - before )) $([[ -e $rf/s.restoring ]] && echo 1 || echo 0)"
  check "backup: ...and the placeholder it issued is still refused afterwards" "1" \
    "$(fvp grant mock-openai-key --machine local --host httpbin.org --var SMOKE_BK_CARRY --placeholder "$late" 2>&1 | grep -c 'was already issued')"
  fresh
  t=$(date +%s)
  for d in $((t - 1)) "$t" $((t + 1)) $((t + 2)); do mkdir -p "$rf/s.pre-restore-$d"; echo x >"$rf/s.pre-restore-$d/x"; done
  fvp restore "$rf/old.vpbak" --key "$bk_key" --force >"$rf/out" 2>&1; rc=$?
  check "backup: a forced restore whose aside name is taken still succeeds and keeps bin" "0 marker" \
    "$rc $(cat "$rf/s/bin/marker" 2>&1)"
  fresh
  cc -shared -fPIC -o "$rf/trace.so" probes/syscall-trace.c -ldl
  echo 0 >"$rf/fail-swap"
  grants_before=$(sha256sum <"$rf/s/grants.tsv")
  LD_PRELOAD=$rf/trace.so VP_FAIL_RENAME=$rf/s VP_FAIL_RENAME_N=$rf/fail-swap fvp restore "$rf/old.vpbak" --key "$bk_key" --force >"$rf/out" 2>&1; rc=$?
  check "backup: a swap that fails after the old state was set aside puts it back, with its bin" "1 same marker 0" \
    "$rc $([[ $(sha256sum <"$rf/s/grants.tsv" 2>/dev/null) == "$grants_before" ]] && echo same || echo changed) $(cat "$rf/s/bin/marker" 2>&1) $([[ -e $rf/s.restoring ]] && echo 1 || echo 0)"
  fresh
  rm -f "$rf/trace.log"
  LD_PRELOAD=$rf/trace.so VP_TRACE=$rf/trace.log fvp restore "$rf/old.vpbak" --key "$bk_key" --force >/dev/null 2>&1
  check "backup: restore fsyncs the staged ledger before the swap and the parent directory after it" "yes yes" \
    "$(awk -v r="$rf" '$1 == "fsync" && $2 == r "/s.restoring/placeholders.issued" {ledger = NR}
        $1 == "rename" && $2 == r "/s.restoring" && $3 == r "/s" {swap = NR}
        $1 == "fsync" && $2 == r {parent = NR}
        END {print (ledger && swap && ledger < swap ? "yes" : "no"), (swap && parent > swap ? "yes" : "no")}' "$rf/trace.log")"
  rm -rf "$rf"
fi
if [[ -f $bk_key ]]; then
  sb=$(mktemp -d)
  brun() { VP_BACKUP_DIR=$sb/local VP_BACKUP_KEEP=2 "$@" $vp backup run 2>&1; echo "exit $?"; }
  check "ui: backups that stay on the broker say so" "local" "$(brun >/dev/null; uapi $ui/api/state | jq -r .backup.state)"
  for _ in 1 2 3; do sleep 1; brun env VP_BACKUP_TO="$sb/off dir" >/dev/null; done
  check "backup run: keeps the newest VP_BACKUP_KEEP=2, here and at VP_BACKUP_TO" "2 2 same" \
    "$(ls "$sb/local" | wc -l) $(ls -A "$sb/off dir" | wc -l) $(diff <(ls "$sb/local") <(ls "$sb/off dir") >/dev/null && echo same)"
  newest=$(ls "$sb/local" | tail -1)
  check "backup run: the offsite copy restores, without the backup status" "1 none" \
    "$(restore_to "$sb/r" "$sb/off dir/$newest" | grep -c '^restored') $([[ -e $sb/r/backup.status ]] && echo status || echo none)"
  check "ui: backups OK, with the newest file and where it went" "ok $newest $sb/off dir" \
    "$(uapi $ui/api/state | jq -r '"\(.backup.state) \(.backup.file) \(.backup.to)"')"
  out=$(brun env VP_BACKUP_TO='sh:echo "ssh: connect to host nas port 22: No route to host" >&2; exit 255')
  check "backup run: a failed copy fails the run, with the reason in the log" "1 exit 1" \
    "$(grep -c '^vp: backup run FAILED: copying to sh:echo … failed: sh (exit status: 255): ssh: connect to host nas' <<<"$out") ${out##*$'\n'}"
  check "ui: the failure and its reason are on the owner page, the command's text is not" "failed true false" \
    "$(uapi $ui/api/state | jq -r '"\(.backup.state) \(.backup.error | contains("No route to host")) \(.backup.to | contains("connect"))"')"
  out=$(brun env VP_BACKUP_TO=http://127.0.0.1:1/bucket AWS_ACCESS_KEY_ID=x AWS_SECRET_ACCESS_KEY=y)
  check "backup run: an unreachable S3 target fails the run" "1" "$(grep -c '^vp: backup run FAILED: copying to http://127.0.0.1:1/bucket failed: curl: (7)' <<<"$out")"
  out=$(brun env VP_BACKUP_TO=nas)
  check "backup run: a VP_BACKUP_TO it can't read fails the run" "1" "$(grep -c 'VP_BACKUP_TO: expected HOST:DIR' <<<"$out")"
  brun env VP_BACKUP_TO="$sb/off dir" >/dev/null
  check "ui: the next good run clears the failure" "ok" "$(uapi $ui/api/state | jq -r .backup.state)"
  check "backup run: refuses a backup directory inside the state" "1" \
    "$(VP_BACKUP_DIR=.state/bk $vp backup run 2>&1 | grep -c 'inside the state directory')"
  rm -rf "$sb" .state/bk
fi
