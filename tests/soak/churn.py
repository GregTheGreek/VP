#!/usr/bin/env python3
"""Grant churn for the soak test, on the broker (from tests/, with VP_RETAIN set).

Usage: churn.py SECONDS EVERY MACHINE...

Until SECONDS pass, every EVERY seconds it issues or revokes grants so each machine
holds about four active ones, with TTLs from 45 s to 10 min or none; every 5 minutes
it runs `vp prune --older-than 2m`, and every 10 minutes revokes every active grant of
one machine (`vp revoke --machine` would also revoke the machine's token, which smoke.sh
and install-e2e.sh check, and stop its traffic for the rest of the run). Each grant is for echo.soak.test, GET /soak/*, as SOAK_A_S<n> (Authorization)
or SOAK_X_S<n> (X-Api-Key) for secret soak-s<n>, so the variable names the secret.

Writes, under ~/soak:
  ledger.tsv   placeholder, grant id, machine, var (the analysis maps placeholders to grants)
  churn.tsv    time, action, argument, exit code, milliseconds (each includes the reload)
  churn.err    stderr of failed vp commands
  extra/<machine>.env  STOLEN_<var>: two active placeholders of other machines;
               REPLAY_<var>: two of this machine's placeholders that ended (expired 5 s ago or more) (agent.sh fetches it)
"""
import os
import random
import subprocess
import sys
import time

secs, every, machines = float(sys.argv[1]), float(sys.argv[2]), sys.argv[3:]
home = os.path.expanduser("~/soak")
os.makedirs(f"{home}/extra", exist_ok=True)
ledger = open(f"{home}/ledger.tsv", "a", buffering=1)
log = open(f"{home}/churn.tsv", "a", buffering=1)
errs = open(f"{home}/churn.err", "a", buffering=1)
VARS = [f"SOAK_{h}_S{n}" for h in "AX" for n in range(1, 7)]
grants = {}


def vp(action, *args):
    t = time.time()
    p = subprocess.run(["../target/release/vp", *args], capture_output=True, text=True)
    log.write(f"{t:.3f}\t{action}\t{args[-1]}\t{p.returncode}\t{(time.time() - t) * 1000:.0f}\n")
    if p.returncode:
        errs.write(f"{t:.3f} {' '.join(args)}: {p.stderr.strip()}\n")
    return p


def active(m=None):
    now = time.time()
    return [p for p, g in grants.items() if not g["ended"] and (not g["expires"] or g["expires"] > now) and m in (None, g["machine"])]


def issue(m):
    taken = {grants[p]["var"] for p in active(m)}
    var = random.choice([v for v in VARS if v not in taken])
    ttl = random.choice([None, None, 45, 90, 180, 300, 600])
    args = ["grant", f"soak-s{var[-1]}", "--machine", m, "--var", var,
            "--host", "echo.soak.test", "--method", "GET", "--path", "/soak/*"]
    args += ["--header", "x-api-key"] if var.startswith("SOAK_X_") else []
    args += ["--ttl", f"{ttl}s"] if ttl else []
    t = time.time()
    p = vp("grant", *args)
    line = next((l for l in p.stdout.splitlines() if l.startswith(var + "=ph_")), None)
    gid = next((l.split()[1] for l in p.stderr.splitlines() if l.startswith("grant ")), None)
    if line and gid:
        ph = line.split("=", 1)[1]
        grants[ph] = dict(id=gid, machine=m, var=var, expires=t + ttl if ttl else 0, ended=None)
        ledger.write(f"{ph}\t{gid}\t{m}\t{var}\n")


def revoke(ph):
    if vp("revoke", "revoke", ph).returncode == 0:
        grants[ph]["ended"] = time.time()


def publish():
    now = time.time()
    for m in machines:
        theirs = [p for p in active() if grants[p]["machine"] != m]
        ended = [p for p, g in grants.items() if g["machine"] == m and (g["ended"] or (g["expires"] and g["expires"] <= now - 5))]
        lines = [f"STOLEN_{grants[p]['var']}={p}" for p in random.sample(theirs, min(2, len(theirs)))]
        lines += [f"REPLAY_{grants[p]['var']}={p}" for p in random.sample(ended, min(2, len(ended)))]
        tmp = f"{home}/extra/{m}.env.tmp"
        with open(tmp, "w") as f:
            f.write("\n".join(lines) + "\n")
        os.rename(tmp, f"{home}/extra/{m}.env")


for m in machines:
    for _ in range(4):
        issue(m)
publish()
start = time.time()
last_prune = last_machine = last_publish = start
while time.time() < start + secs:
    time.sleep(every)
    for m in machines:
        n = len(active(m))
        r = random.random()
        if n < 3 or (n < 6 and r < 0.35):
            issue(m)
        elif n > 5 or r > 0.75:
            revoke(random.choice(active(m)))
    now = time.time()
    if now - last_prune >= 300:
        vp("prune", "prune", "--older-than", "2m")
        last_prune = now
    if now - last_machine >= 600:
        m = random.choice(machines)
        for p in active(m):
            revoke(p)
        last_machine = now
    if now - last_publish >= 60:
        publish()
        last_publish = now
