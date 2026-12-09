#!/usr/bin/env python3
"""Checks a soak run's records and prints a report. Exits 1 if any check fails.

Usage: analyze.py DIR   (vm/soak.sh downloads these into DIR)
  results/<machine>.jsonl  each machine's requests: t, rt (runtime), via (soak: its own
                           placeholder; post: own, outside the rules; stolen: another
                           machine's; replay: its own ended one), var, ph, rid, st, err, got, ms;
                           start_ms per `vp run`; run_failed when vp run refused to start
  echo.log      the upstream's view, broker clock: time, method, path (ends in rid), got
  ledger.tsv    placeholder, grant, machine, var (from churn.py)
  events.tsv    the broker's grant events (issued, revoked, with expiry)
  churn.tsv     each vp command: time, action, argument, exit code, ms (including reload)
  audit.tsv     `vp audit` at the end
  samples.tsv   the broker's resources over time (sample.sh)
  proxy-errors.txt, serve-errors.txt  warnings and errors from iron-proxy's and vp serve's logs

A swap is the echo receiving a real value. Each must be the grant's own secret, from the
grant's machine, between its issue and its end; after a revoke the proxy must stop
swapping once `vp revoke` returns (it reloads before returning), and after an expiry
within EXPIRY_GRACE seconds (`vp serve` reloads within a second).
"""
import collections
import glob
import json
import os
import statistics
import sys

d = sys.argv[1]
EXPIRY_GRACE, REVOKE_GRACE = 3.0, 1.0
fails = []


def rows(name):
    p = os.path.join(d, name)
    return [l.rstrip("\n").split("\t") for l in open(p) if l.strip()] if os.path.exists(p) else []


def pct(xs, q):
    xs = sorted(xs)
    return xs[min(len(xs) - 1, int(q / 100 * len(xs)))] if xs else 0


def lat(xs):
    return f"p50 {pct(xs, 50):.0f} ms, p95 {pct(xs, 95):.0f}, p99 {pct(xs, 99):.0f}, max {max(xs, default=0):.0f} (n={len(xs)})"


def check(name, ok, detail=""):
    print(f"{'PASS' if ok else 'FAIL'}  {name}{': ' + detail if detail else ''}")
    if not ok:
        fails.append(name)


ledger = {r[0]: dict(id=r[1], machine=r[2], var=r[3]) for r in rows("ledger.tsv")}
by_id = {g["id"]: dict(g, ph=ph) for ph, g in ledger.items()}
for at, ev, gid, *rest in rows("events.tsv"):
    if gid in by_id:
        g = by_id[gid]
        g[ev] = float(at)
        g["expires"] = float(rest[7])
samples = rows("samples.tsv")
cutoff = float(samples[-1][0]) if len(samples) > 1 else float("inf")
for g in by_id.values():
    ends = [x for x in (g.get("revoked"), g["expires"] or None) if x and x <= cutoff]
    g["ended"] = min(ends) if ends else None
    g["how"] = "revoked" if g.get("revoked") and g["ended"] == g.get("revoked") else "expired" if g["ended"] else None
done = {}
for t, action, arg, rc, ms in rows("churn.tsv"):
    if action.startswith("revoke") and rc == "0":
        done[(action, arg)] = float(t) + float(ms) / 1000
for g in by_id.values():
    if g["how"] == "revoked":
        g["revoke_done"] = done.get(("revoke", g["ph"])) or done.get(("revoke-machine", g["machine"]))

reqs, starts, run_failed = {}, collections.defaultdict(list), collections.Counter()
for path in sorted(glob.glob(os.path.join(d, "results", "*.jsonl"))):
    m = os.path.basename(path)[: -len(".jsonl")]
    for line in open(path):
        try:
            r = json.loads(line)
        except ValueError:
            continue
        if "run_failed" in r:
            run_failed[m] += 1
        elif "start_ms" in r:
            starts[r["rt"]].append(r["start_ms"])
        elif "rid" in r:
            r["machine"] = m
            reqs[r["rid"]] = r
echo = {}
for t, method, path, got in rows("echo.log"):
    echo[path.rsplit("/", 1)[-1]] = (float(t), got)

print(f"# Soak report\n")
dur = (max(e[0] for e in echo.values()) - min(e[0] for e in echo.values())) / 60 if echo else 0
print(f"{len(reqs)} requests from {len(glob.glob(os.path.join(d, 'results', '*.jsonl')))} machines over {dur:.0f} min; "
      f"{len(by_id)} grants issued, {sum(g['how'] == 'revoked' for g in by_id.values())} revoked, "
      f"{sum(g['how'] == 'expired' for g in by_id.values())} expired")
c = collections.Counter(a for _, a, *_ in rows("churn.tsv"))
print(f"vp commands: {dict(c)}; failed: {sum(r[3] != '0' for r in rows('churn.tsv'))}\n")

swaps = wrong_secret = wrong_machine = unknown = 0
late_expiry, late_revoke, early, after_revoke_done = [], [], [], []
missed = collections.Counter()
for rid, r in reqs.items():
    e = echo.get(rid)
    g = by_id.get(ledger.get(r["ph"], {}).get("id"))
    if not e:
        continue
    t, got = e
    if got.startswith("soak-s"):
        swaps += 1
        if not g:
            unknown += 1
            continue
        if got != "soak-s" + g["var"][-1]:
            wrong_secret += 1
        if r["machine"] != g["machine"]:
            wrong_machine += 1
        if t < g.get("issued", 0):
            early.append(t - g["issued"])
        if g["ended"] and t > g["ended"]:
            (late_revoke if g["how"] == "revoked" else late_expiry).append(t - g["ended"])
            if g.get("revoke_done") and t > g["revoke_done"] + REVOKE_GRACE:
                after_revoke_done.append(t - g["revoke_done"])
    elif got == "placeholder" and r["via"] == "soak" and g:
        active = t >= g.get("issued", 0) and (not g["ended"] or t < g["ended"])
        missed["while active" if active else "after the grant ended (pruned from the config)"] += 1
print("## Swaps")
check("every swap carried the grant's own secret", wrong_secret == 0, f"{wrong_secret} wrong of {swaps}")
check("every swap came from the grant's machine", wrong_machine == 0, f"{wrong_machine} from another machine")
check("every swapped placeholder is a known grant", unknown == 0, f"{unknown} unknown")
check("no swap before the grant was issued", not early, f"{len(early)}")
check(f"no swap more than {REVOKE_GRACE:.0f} s after `vp revoke` returned", not after_revoke_done,
      f"{len(after_revoke_done)}, max {max(after_revoke_done, default=0):.2f} s")
check(f"no swap more than {EXPIRY_GRACE:.0f} s after expiry", all(x <= EXPIRY_GRACE for x in late_expiry),
      f"{len(late_expiry)} after expiry, max {max(late_expiry, default=0):.2f} s")
print(f"      swaps after the revoke was written (while `vp revoke` reloaded): {len(late_revoke)}, max {max(late_revoke, default=0) * 1000:.0f} ms")
check("own placeholder inside its rules never went out unswapped while active", missed["while active"] == 0,
      f"{dict(missed)}")

print("\n## Outcomes by kind")
out = collections.defaultdict(collections.Counter)
for r in reqs.values():
    got = r.get("got") or ""
    key = (f"{r['st']} " + (r["err"] or ("real secret" if got.startswith("soak-s") else got))).strip()
    out[r["via"]][key] += 1
for via, cnt in sorted(out.items()):
    print(f"  {via:7} {dict(cnt.most_common())}")
real = lambda via: sum(n for k, n in out[via].items() if "real secret" in k)
check("stolen placeholders never got a real value", real("stolen") == 0, f"{real('stolen')}")
check("replayed (ended) placeholders never got a real value", real("replay") == 0, f"{real('replay')}")
check("POSTs outside the rules never got a real value", real("post") == 0, f"{real('post')}")
transport = sum(1 for r in reqs.values() if r["st"] == 0 or r["st"] >= 500)
check("no transport errors or 5xx", transport == 0,
      f"{transport}: {dict(collections.Counter(r['err'] or str(r['st']) for r in reqs.values() if r['st'] == 0 or r['st'] >= 500))}")
check("every vp run started", not run_failed, f"{dict(run_failed)}")

print("\n## Audit")
audit = collections.defaultdict(list)
for row in rows("audit.tsv")[1:]:
    if len(row) == 6 and row[3] not in ("issued", "revoked", "expired") and "/soak/" in row[4]:
        audit[row[4].rsplit("/", 1)[-1]].append((row[1], row[2], row[3]))
expect_n = mismatch = missing = extra = 0
examples = []
for rid, r in reqs.items():
    g = ledger.get(r["ph"])
    err, got = r["err"], r.get("got") or ""
    if r["st"] == 200 and got.startswith("soak-s"):
        ev = "swapped"
    elif r["st"] == 200 and got == "placeholder" and r["via"] == "post":
        ev = "not-swapped:outside-rules"
    elif r["st"] == 403 and err.startswith("credential_"):
        ev = "rejected:" + err.removeprefix("credential_")
    else:
        ev = None
    have = audit.pop(rid, [])
    if ev is None:
        extra += len(have) if got == "placeholder" and r["via"] != "post" else 0
        continue
    expect_n += 1
    want = (g["id"] if g else "?", r["machine"], ev)
    if not have:
        missing += 1
    elif have != [want]:
        mismatch += 1
        if len(examples) < 3:
            examples.append(f"{rid}: want {want}, audit {have}")
print(f"      {expect_n} requests that should be audited")
check("every such request has an audit row", missing == 0, f"{missing} missing")
check("each row names the right grant, machine and event", mismatch == 0, f"{mismatch} wrong {examples}")
check("no audit rows for unknown requests", not audit and not extra, f"{len(audit)} unmatched, {extra} for unswapped")
ev = collections.Counter(r[3] for r in rows("audit.tsv")[1:] if len(r) == 6)
issued = sum(1 for g in by_id.values() if "issued" in g)
check("audit has an issued event per grant", ev["issued"] >= issued, f"{ev['issued']} rows, {issued} grants")
check("audit has a revoked event per revoked grant", ev["revoked"] >= sum(g["how"] == "revoked" for g in by_id.values()),
      f"{ev['revoked']} rows")
check("audit has an expired event per expired grant", ev["expired"] >= sum(g["how"] == "expired" for g in by_id.values()),
      f"{ev['expired']} rows")
print(f"      audit events: {dict(ev)}")

print("\n## Latency (machine clock, through vp run, proxy MITM and the echo on the broker)")
for rt in ("curl", "node", "python"):
    xs = [r["ms"] for r in reqs.values() if r["rt"] == rt and r["via"] == "soak" and r["st"] == 200]
    print(f"  {rt:6} swapped GET: {lat(xs)}")
for rt in ("curl", "node", "python"):
    print(f"  {rt:6} vp run to first line of the client: {lat(starts[rt])}")
rej = [r["ms"] for r in reqs.values() if r["st"] == 403]
print(f"  rejections (403 from deny_tokens): {lat(rej)}")
t0 = min((r["t"] for r in reqs.values()), default=0)
win = collections.defaultdict(list)
for r in reqs.values():
    if r["via"] == "soak" and r["st"] == 200:
        win[int((r["t"] - t0) / 600000)].append(r["ms"])
print("  by 10-minute window: " + "; ".join(f"{k * 10}-{k * 10 + 10} min p50 {pct(v, 50)} p99 {pct(v, 99)}" for k, v in sorted(win.items())))
early_p99, late_p99 = pct(win[min(win)], 99) if win else 0, pct(win[max(win)], 99) if win else 0
check("p99 latency does not drift up over the run (last window ≤ 2× first)", late_p99 <= 2 * max(early_p99, 20),
      f"{early_p99} → {late_p99} ms")
for action in ("grant", "revoke", "revoke-machine", "prune"):
    xs = [float(r[4]) for r in rows("churn.tsv") if r[1] == action]
    if xs:
        print(f"  vp {action} (with reload): {lat(xs)}")

print("\n## Broker resources")
s = rows("samples.tsv")
if len(s) > 2:
    head, data = s[0], [dict(zip(s[0], map(float, r))) for r in s[1:] if len(r) == len(s[0])]
    n = max(1, len(data) // 6)
    first, last = data[n : 2 * n], data[-n:]
    avg = lambda part, k: statistics.mean(x[k] for x in part)
    mins = (data[-1]["time"] - data[0]["time"]) / 60
    for k in ("proxy_rss_kb", "proxy_fds", "proxy_threads", "serve_rss_kb", "serve_fds", "serve_threads", "echo_fds"):
        print(f"  {k:15} start {avg(first, k):9.0f}  end {avg(last, k):9.0f}  max {max(x[k] for x in data):9.0f}")
    for k in ("proxy_cpu_s", "serve_cpu_s"):
        print(f"  {k:15} {data[-1][k] - data[0][k]:.0f} CPU seconds over {mins:.0f} min")
    for k in ("audit_log", "vp_log", "echo_log", "events_tsv", "config_bytes", "grants_rows"):
        rate = (data[-1][k] - data[0][k]) / max(mins, 1) * 60
        print(f"  {k:15} {data[-1][k]:12.0f} at the end, {rate / (1e6 if 'log' in k or 'tsv' in k else 1):.1f}{' MB' if 'log' in k or 'tsv' in k else ''} per hour")
    check("iron-proxy RSS does not grow over the run (end ≤ 1.5× start + 20 MB)",
          avg(last, "proxy_rss_kb") <= 1.5 * avg(first, "proxy_rss_kb") + 20000)
    check("iron-proxy file descriptors do not grow (end ≤ start + 50)", avg(last, "proxy_fds") <= avg(first, "proxy_fds") + 50)
    check("vp serve RSS, fds and threads do not grow",
          avg(last, "serve_rss_kb") <= 1.5 * avg(first, "serve_rss_kb") + 5000 and avg(last, "serve_fds") <= avg(first, "serve_fds") + 10
          and avg(last, "serve_threads") <= avg(first, "serve_threads") + 10)
    check("rendered config stays bounded (end ≤ 2× start)", avg(last, "config_bytes") <= 2 * avg(first, "config_bytes") + 2000)

print("\n## Logs")
for name in ("proxy-errors.txt", "serve-errors.txt"):
    lines = [l.strip() for l in open(os.path.join(d, name))] if os.path.exists(os.path.join(d, name)) else []
    kinds = collections.Counter(l[:110] for l in lines)
    print(f"  {name}: {len(lines)} lines" + "".join(f"\n    {n}x {k}" for k, n in kinds.most_common(6)))
reload_fail = sum(1 for l in open(os.path.join(d, "serve-errors.txt"))) if os.path.exists(os.path.join(d, "serve-errors.txt")) else 0
check("no failed reloads (vp commands and vp serve)", reload_fail == 0 and all(r[3] == "0" for r in rows("churn.tsv")),
      f"{reload_fail} vp serve errors, {sum(r[3] != '0' for r in rows('churn.tsv'))} failed vp commands")

print(f"\n{len(fails)} check(s) failed" if fails else "\nall checks passed")
sys.exit(1 if fails else 0)
