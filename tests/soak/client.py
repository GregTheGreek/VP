"""Soak client for Python (urllib), run under `vp run`. See vm/soak.sh for the record format."""
import json, os, re, time, uuid, urllib.error, urllib.request

URL = "https://echo.soak.test/soak/"
out = open(os.path.expanduser("~/soak/results.jsonl"), "a", buffering=1)
now = lambda: int(time.time() * 1000)
out.write(json.dumps({"t": now(), "rt": "python", "start_ms": now() - int(os.environ["SOAK_T0"])}) + "\n")
plan = []
for k, v in sorted(os.environ.items()):
    m = re.fullmatch(r"(?:(STOLEN|REPLAY)_)?(SOAK_[AX]_\w+)", k)
    if m:
        plan.append(((m[1] or "soak").lower(), m[2], v))


def send(via, var, ph, method):
    header = "X-Api-Key" if var.startswith("SOAK_X_") else "Authorization"
    value = ph if header == "X-Api-Key" else "Bearer " + ph
    rid = uuid.uuid4().hex[:16]
    req = urllib.request.Request(URL + f"{var}/python/{via}/{rid}", method=method, headers={header: value}, data=b"x" if method == "POST" else None)
    t, rec = now(), {"st": 0, "err": "", "got": ""}
    try:
        with urllib.request.urlopen(req, timeout=20) as r:
            rec.update(st=r.status, got=json.load(r).get("got", ""))
    except urllib.error.HTTPError as e:
        rec["st"] = e.code
        try:
            rec["err"] = json.load(e).get("error", "")
        except Exception:
            pass
    except Exception as e:
        rec["err"] = type(e).__name__
    rec.update(t=t, rt="python", via=via, var=var, ph=ph, rid=rid, ms=now() - t)
    out.write(json.dumps(rec) + "\n")


end = time.time() + float(os.environ.get("SOAK_SECONDS", "30"))
tick = 0
while time.time() < end:
    start = time.time()
    for via, var, ph in plan:
        send(via, var, ph, "GET")
    own = [p for p in plan if p[0] == "soak"]
    if tick % 5 == 0 and own:
        send("post", own[tick % len(own)][1], own[tick % len(own)][2], "POST")
    tick += 1
    time.sleep(max(0, float(os.environ.get("SOAK_INTERVAL", "1")) - (time.time() - start)))
