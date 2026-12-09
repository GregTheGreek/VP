call POST $url ph_fixture_openai_7f3a9c4e8b21d605 >/dev/null
lr=$(mktemp -d)
grep '"msg":"request"' .state/audit.log >"$lr/real.log"
log_copies=$((262144 / (1 + $(wc -c <"$lr/real.log")) + 1))
( while [[ ! -e $lr/done ]]; do VP_AUDIT_LOG=$lr/r.log $vp audit 2>&1 >/dev/null | tail -1 >"$lr/err" ||
  echo "$(cat "$lr/err")" >>"$lr/readfail"; done ) & reader=$!
for _ in $(seq "$log_copies"); do cat "$lr/real.log"; done | VP_LOG_MAX=64K VP_LOG_KEEP=1000 $vp log "$lr/r.log" >/dev/null
touch "$lr/done"; wait $reader
for _ in $(seq "$log_copies"); do cat "$lr/real.log"; done >"$lr/whole.log"
check "vp log: the real-request fixture exercises rotation" "yes" "$([[ $(rotated "$lr/r.log" | wc -l) -gt 0 ]] && echo yes)"
check "vp log: every line kept, in order, across $(rotated "$lr/r.log" | wc -l) rotated files" "same" \
  "$(cat $(rotated "$lr/r.log") "$lr/r.log" | cmp -s - "$lr/whole.log" && echo same)"
check "vp log: no file past VP_LOG_MAX, each ends on a whole line" "0" \
  "$(for f in $(rotated "$lr/r.log"); do [[ $(stat -c %s "$f") -le 65536 && $(tail -c1 "$f" | od -An -c | tr -d ' ') == '\n' ]] || echo "$f"; done | wc -l)"
check "vp audit: rotated files read like one log" "same" \
  "$(cmp -s <(VP_AUDIT_LOG=$lr/r.log $vp audit 2>&1) <(VP_AUDIT_LOG=$lr/whole.log $vp audit 2>&1) && echo same)"
check "vp audit: readers during rotation never failed" "0" \
  "$(if [[ -s $lr/readfail ]]; then echo "$(wc -l <"$lr/readfail"), first: $(head -1 "$lr/readfail")"; else echo 0; fi)"
seq 5000 | VP_LOG_MAX=4K VP_LOG_KEEP=3 $vp log "$lr/k.log" >/dev/null
check "vp log: keeps VP_LOG_KEEP rotated files, drops the oldest" "k.log k.log.1 k.log.2 k.log.3 | 5000" \
  "$(cd "$lr" && ls k.log* | sort -V | paste -sd' ') | $(cat "$lr"/k.log.3 "$lr"/k.log.2 "$lr"/k.log.1 "$lr"/k.log | tail -1)"
head -c 40 "$lr/real.log" | $vp log "$lr/torn.log" >/dev/null
head -1 "$lr/real.log" | $vp log "$lr/torn.log" >/dev/null
check "vp log: a restart after a torn final line keeps the next request on its own line" "2 same" \
  "$(wc -l <"$lr/torn.log") $(tail -1 "$lr/torn.log" | cmp -s - <(head -1 "$lr/real.log") && echo same)"

id_openai=$($vp audit --grant ph_fixture_openai_7f3a9c4e8b21d605 | awk -F'\t' '$4 == "swapped" {print $2; exit}')
tpl=$(grep '"msg":"request"' .state/audit.log | grep "\"id\":\"$id_openai\"" | grep '"swapped"' | tail -1)
synth() {
  awk -v n="$1" -v tpl="$tpl" 'BEGIN { for (i = 0; i < n; i++) {
    t = i + (i % 10 == 3 ? 2 : 0) # a few lines written up to 2 ms late
    l = tpl; sub(/"time":"[^"]*"/, sprintf("\"time\":\"2026-01-%02dT%02d:%02d:%02d.%03dZ\"", 1 + int(t / 86400000), int(t / 3600000) % 24, int(t / 60000) % 60, int(t / 1000) % 60, t % 1000), l)
    if (i % 7 == 0) sub(/"path":"[^"]*"/, "\"path\":\"/anything/openai/ph_fixture_openai_7f3a9c4e8b21d605/x\"", l)
    print l } }'
}
rss() {
  /usr/bin/time -f '%M' -o "$lr/rss" bash -c "VP_AUDIT_LOG=$1 $vp audit --grant $id_openai >$lr/out 2>/dev/null"
  echo "$(cat "$lr/rss") $(awk -F'\t' '$4 == "swapped"' "$lr/out" | wc -l) $(awk -F'\t' 'NR > 2 && $1 < prev {n++} {prev = $1} END {print n + 0}' "$lr/out") $(grep -c ph_fixture "$lr/out")"
}
if [[ -x /usr/bin/time && -n $tpl ]]; then
  mkdir "$lr/small" "$lr/big"
  synth 20000 | $vp log "$lr/small/audit.log" >/dev/null
  synth 400000 | $vp log "$lr/big/audit.log" >/dev/null
  read -r small_kb small_n small_ooo small_ph <<<"$(rss "$lr/small/audit.log")"
  start_ns=$(date +%s%N)
  read -r big_kb big_n big_ooo big_ph <<<"$(rss "$lr/big/audit.log")"
  big_s=$(( ($(date +%s%N) - start_ns) / 1000000 ))
  big_mb=$(( $(cat "$lr"/big/audit.log* | wc -c) / 1048576 ))
  echo "      vp audit: ${small_kb} KB max RSS on $(( $(cat "$lr"/small/audit.log* | wc -c) / 1048576 )) MB of log, ${big_kb} KB and ${big_s} ms on ${big_mb} MB in $(ls "$lr"/big | wc -l) files"
  check "vp audit: every synthetic swap shown, in time order (small, large)" "20000 0 400000 0" "$small_n $small_ooo $big_n $big_ooo"
  check "vp audit: memory flat from 1x to 20x the log (under 8 MB more)" "flat" \
    "$( (( big_kb - small_kb < 8192 )) && echo flat || echo "$small_kb KB -> $big_kb KB")"
  check "vp audit: raw placeholders in rotated logs stay masked" "0 0" "$small_ph $big_ph"
else
  echo "SKIP  vp audit memory: needs /usr/bin/time and a swap line in .state/audit.log"
fi
$vp audit --json --grant "$id_openai" --machine local >"$lr/timeline.jsonl"
check "audit JSONL: each line has exactly the timeline fields and native timestamp" "true" \
  "$(jq -s 'length > 0 and all(.[]; (keys == ["detail","event","grant","machine","run","status","time"]) and (.time | type == "number") and (.run | type == "string"))' "$lr/timeline.jsonl")"
check "audit JSONL: grant and machine filters match the authenticated owner timeline" "same" \
  "$(cmp -s <(jq -cs '.[-2000:] | reverse' "$lr/timeline.jsonl") <(uapi "$ui/api/audit?grant=$id_openai&machine=local" | jq -c .rows) && echo same)"
check "audit JSONL: data fields match the existing TSV contract" "same" \
  "$(cmp -s <(jq -r '[.grant,.machine,.event,.detail,.status,.run] | join("\t")' "$lr/timeline.jsonl") <($vp audit --grant "$id_openai" --machine local | tail -n +2 | cut -f2-) && echo same)"
check "audit JSONL: rotated files match the unrotated timeline" "same" \
  "$(cmp -s <(VP_AUDIT_LOG=$lr/r.log $vp audit --json) <(VP_AUDIT_LOG=$lr/whole.log $vp audit --json) && echo same)"
if [[ -x /usr/bin/time && -n $tpl ]]; then
  /usr/bin/time -f '%M' -o "$lr/json-small-rss" env VP_AUDIT_LOG="$lr/small/audit.log" $vp audit --json --grant "$id_openai" >"$lr/json-small"
  /usr/bin/time -f '%M' -o "$lr/json-big-rss" env VP_AUDIT_LOG="$lr/big/audit.log" $vp audit --json --grant "$id_openai" >"$lr/json-big"
  check "audit JSONL: 400000 swaps and masked hostile paths, with flat streaming memory" "400000 0 1" \
    "$(jq -r 'select(.event == "swapped") | .event' "$lr/json-big" | wc -l) $(grep -c ph_fixture "$lr/json-big") $(( $(cat "$lr/json-big-rss") - $(cat "$lr/json-small-rss") < 8192 ))"
fi
rm -rf "$lr"

ex=$PWD/.state-audit-smoke
mkdir -p "$ex/state" "$ex/exports" "$ex/remote"
cp .state/grants.tsv .state/machines.tsv .state/events.tsv "$ex/state/"
export_env=(env -i PATH="$PATH" HOME="$HOME" VP_STATE="$ex/state" VP_BASE="$PWD/iron-proxy.base.yaml" VP_NO_RELOAD=1
  VP_AUDIT_LOG="$PWD/.state/audit.log" VP_AUDIT_EXPORT_DIR="$ex/exports")
check "audit export: explicitly opt-in" "1" "$($vp audit export >/dev/null 2>&1; echo $?)"
"${export_env[@]}" "$vp" audit export >/dev/null
snapshot=$(find "$ex/exports" -name '*.jsonl' | head -1)
check "audit export: private directory and complete private JSONL file" "700 600 true" \
  "$(stat -c %a "$ex/exports") $(stat -c %a "$snapshot") $(jq -s 'length > 0 and all(.[]; has("time") and has("event"))' "$snapshot")"
check "audit export: full snapshot equals the CLI timeline" "same" \
  "$(cmp -s "$snapshot" <("${export_env[@]}" "$vp" audit --json) && echo same)"
check "audit export: refuses a destination inside state, including symlinks" "1 1" \
  "$(VP_AUDIT_EXPORT_DIR=$PWD/.state/export $vp audit export >/dev/null 2>&1; echo $?) $(ln -s "$PWD/.state" "$ex/state-link"; VP_AUDIT_EXPORT_DIR=$ex/state-link $vp audit export >/dev/null 2>&1; echo $?)"
rmdir .state/export
python3 -I -c '
import fcntl, pathlib, sys, time
p = pathlib.Path(sys.argv[1])
with (p / "exports/.export.lock").open("w") as f:
    fcntl.flock(f, fcntl.LOCK_EX)
    (p / "locked").touch()
    while not (p / "unlock").exists():
        time.sleep(.05)
' "$ex" & export_lock=$!
wait_until 5 test -f "$ex/locked"
check "audit export: overlapping exporters refuse rather than publish two snapshots" "1" \
  "$("${export_env[@]}" "$vp" audit export 2>&1 | grep -c 'another audit export is running')"
touch "$ex/unlock"; wait "$export_lock"
cp "$ex/state/grants.tsv" "$ex/grants.saved"
printf 'malformed\n' >"$ex/state/grants.tsv"
"${export_env[@]}" "$vp" audit export >"$ex/failure.log" 2>&1
check "audit export: failed reads keep the previous snapshot and publish no partial file" "1 0 same" \
  "$(find "$ex/exports" -name '*.jsonl' | wc -l) $(find "$ex/exports" -name '*.tmp' | wc -l) $(cmp -s "$snapshot" <($vp audit --json) && echo same)"
mv "$ex/grants.saved" "$ex/state/grants.tsv"
bad_destinations=0
for to in 'http://example.com/bucket' 'https://user:MOCK-audit-url@example.com/bucket' 'https://example.com/bucket?token=MOCK-audit-url' 'file:///bucket'; do
  out=$("${export_env[@]}" VP_AUDIT_EXPORT_TO="$to" "$vp" audit export 2>&1)
  [[ $out == *'VP_AUDIT_EXPORT_TO: expected'* && $out != *MOCK-audit-url* ]] && bad_destinations=$((bad_destinations + 1))
done
check "audit export: refuses insecure remote or credential-bearing URLs without repeating them" "4" "$bad_destinations"
check "audit export: an invalid destination is refused before any local snapshot is published" "1 0" \
  "$(find "$ex/exports" -name '*.jsonl' | wc -l) $(find "$ex/exports" -name '.*.pending' | wc -l)"
python3 -I -c '
import hashlib, hmac, http.server, json, pathlib, sys, urllib.parse
root = pathlib.Path(sys.argv[1])
class H(http.server.BaseHTTPRequestHandler):
    def do_PUT(self):
        body = self.rfile.read(int(self.headers.get("Content-Length", 0)))
        headers = {k.lower(): v.strip() for k,v in self.headers.items()}
        valid = False
        try:
            auth = dict(p.strip().split("=", 1) for p in headers["authorization"].split(" ", 1)[1].split(","))
            key_id, date, region, service, _ = auth["Credential"].split("/")
            signed = auth["SignedHeaders"].split(";")
            path = urllib.parse.urlsplit(self.path)
            canonical = "\n".join(["PUT", path.path, path.query, *(f"{h}:{headers[h]}" for h in signed), "", ";".join(signed), headers["x-amz-content-sha256"]])
            scope = f"{date}/{region}/{service}/aws4_request"
            text = "\n".join(["AWS4-HMAC-SHA256", headers["x-amz-date"], scope, hashlib.sha256(canonical.encode()).hexdigest()])
            key = b"AWS4MOCK-audit-secret"
            for part in (date, region, service, "aws4_request"):
                key = hmac.new(key, part.encode(), hashlib.sha256).digest()
            valid = hmac.compare_digest(hmac.new(key, text.encode(), hashlib.sha256).hexdigest(), auth["Signature"]) and key_id == "AUDITKEY" and headers.get("x-amz-security-token") == "MOCK-audit-session"
        except (KeyError, ValueError):
            pass
        with (root / "requests.jsonl").open("a") as f:
            f.write(json.dumps({"method": "PUT", "valid": valid}) + "\n")
        if (root / "redirect-upload").exists():
            self.send_response(307)
            self.send_header("Location", "http://127.0.0.1:19797/elsewhere/" + pathlib.PurePosixPath(self.path).name)
            self.end_headers()
            return
        failed = (root / "reject-upload").exists()
        if valid and not failed:
            (root / "remote" / pathlib.PurePosixPath(self.path).name).write_bytes(body)
        self.send_response(400 if failed else 200 if valid else 403)
        self.end_headers()
        if failed:
            self.wfile.write(b"<Code>MOCK-audit-error</Code><Message>MOCK-audit-secret</Message>")
    def do_GET(self):
        with (root / "requests.jsonl").open("a") as f:
            f.write(json.dumps({"method": self.command, "valid": False}) + "\n")
        self.send_response(403)
        self.end_headers()
    do_DELETE = do_GET
    def log_message(self, *args):
        pass
http.server.HTTPServer(("127.0.0.1", 19797), H).serve_forever()
' "$ex" & export_s3=$!
export_worker=''
trap 'kill ${export_worker:-} "$export_s3" 2>/dev/null; rm -rf "$ex"' EXIT
wait_until 5 port_up 19797
touch "$ex/redirect-upload"
redirected=$("${export_env[@]}" VP_AUDIT_EXPORT_TO=http://127.0.0.1:19797/bucket/audit \
  AWS_ACCESS_KEY_ID=AUDITKEY AWS_SECRET_ACCESS_KEY=MOCK-audit-secret AWS_SESSION_TOKEN=MOCK-audit-session AWS_REGION=us-east-1 \
  "$vp" audit export 2>&1)
rm "$ex/redirect-upload"
check "audit export: a redirect response is a failed upload, not a saved snapshot" "failed 0" \
  "$([[ $redirected == *'audit upload failed'* && $redirected != *'saved '* ]] && echo failed) $(find "$ex/remote" -name '*.jsonl' | wc -l)"
remote_env=(VP_AUDIT_EXPORT_TO=http://127.0.0.1:19797/bucket/audit
  AWS_ACCESS_KEY_ID=AUDITKEY AWS_SECRET_ACCESS_KEY=MOCK-audit-secret AWS_SESSION_TOKEN=MOCK-audit-session AWS_REGION=us-east-1)
retry_dir=$ex/retry
mkdir -p "$retry_dir"
for old in audit-1-aaaaaaaaaaaaaaaa audit-2-bbbbbbbbbbbbbbbb; do
  printf '{"time":1,"event":"old"}\n' >"$retry_dir/$old.jsonl"
  touch "$retry_dir/.$old.jsonl.pending"
done
touch "$ex/reject-upload"
for _ in 1 2 3; do
  "${export_env[@]}" VP_AUDIT_EXPORT_DIR="$retry_dir" "${remote_env[@]}" "$vp" audit export >/dev/null 2>&1
done
kept=$(cd "$retry_dir" && ls audit-*.jsonl)
check "audit export: a persistent remote failure keeps only the newest un-uploaded snapshot" "1 1 true" \
  "$(echo "$kept" | wc -l) $(find "$retry_dir" -name '.*.pending' | wc -l) $([[ $kept == audit-2-bbbbbbbbbbbbbbbb.jsonl ]] && echo true)"
rm "$ex/reject-upload"
"${export_env[@]}" VP_AUDIT_EXPORT_DIR="$retry_dir" "${remote_env[@]}" "$vp" audit export >/dev/null 2>&1
check "audit export: the retained un-uploaded snapshot is the one retried, and its marker goes once it is uploaded" "$kept 0 1" \
  "$(cd "$ex/remote" && ls audit-*.jsonl | grep -x "$kept") $(find "$retry_dir" -name '.*.pending' | wc -l) $(find "$retry_dir" -name 'audit-*.jsonl' | wc -l)"
rm -f "$ex"/remote/audit-*.jsonl
touch "$ex/reject-upload"
"${export_env[@]}" VP_AUDIT_EXPORT_TO=http://127.0.0.1:19797/bucket/audit VP_AUDIT_EXPORT_INTERVAL=2 \
  AWS_ACCESS_KEY_ID=AUDITKEY AWS_SECRET_ACCESS_KEY=MOCK-audit-secret AWS_SESSION_TOKEN=MOCK-audit-session AWS_REGION=us-east-1 \
  "$vp" serve >"$ex/schedule.log" 2>&1 & export_worker=$!
wait_until 8 grep -q 'audit upload failed' "$ex/schedule.log"
rm "$ex/reject-upload"
exported_twice() { [[ $(find "$ex/remote" -name '*.jsonl' | wc -l) -ge 2 ]]; }
wait_until 12 exported_twice
kill "$export_worker"; wait "$export_worker" 2>/dev/null
kill "$export_s3"; wait "$export_s3" 2>/dev/null
check "audit export: scheduled without UI, recovers from upload failure, signs with session credentials and never lists or deletes" "true true" \
  "$(jq -s 'length >= 3 and all(.[]; .method == "PUT" and .valid)' "$ex/requests.jsonl") $(jq -s 'length > 0 and all(.[]; has("time") and has("status"))' "$ex"/remote/*.jsonl)"
check "audit export: failed remote responses and credentials are not logged" "0" \
  "$(grep -cF -e MOCK- -e AUDITKEY "$ex/schedule.log" "$ex/failure.log" | awk -F: '{n += $NF} END {print n+0}')"
check "audit export: every published scheduled file is whole JSONL and no temp remains" "0 0" \
  "$(for f in "$ex"/exports/*.jsonl; do jq -e -s 'length > 0' "$f" >/dev/null || echo bad; done | wc -l) $(find "$ex/exports" -name '*.tmp' | wc -l)"
rm -f "$ex/failure.log" "$ex/schedule.log"
trap - EXIT
