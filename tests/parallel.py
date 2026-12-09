#!/usr/bin/env python3
import concurrent.futures
import os
from pathlib import Path
import select
import shutil
import signal
import subprocess
import sys
import threading
import time

root = Path(__file__).resolve().parent.parent
out = root / "tests/.state/e2e"
jobs = int(os.environ.get("VP_E2E_JOBS", "16"))
profiles, sections = sys.argv[1].split(","), sys.argv[2:]
stores = {"aws-store", "vault", "store-switch"}
files = sorted((root / "tests/smoke").glob("[0-9]*.sh"))
names = [p.stem.split("-", 1)[1] for p in files]
sections = sections or names
weights = {"store-switch": 54, "aws-store": 53, "ask": 48, "oauth2": 48, "notailnet": 43,
           "actions": 30, "oauth": 25, "bws": 24, "preset-refusals": 19,
           "harnesses": 19, "vault": 17, "presets": 17, "grants": 15, "log": 14}
tasks = []
for profile in profiles:
    chosen = [s for s in sections if profile == profiles[0] or s in stores]
    if "devcontainer" in chosen:
        tasks.append((profile, "native", ["devcontainer"]))
    chosen = [s for s in chosen if s not in {"leak", "devcontainer"}]
    groups = [[] for _ in range(min(jobs, len(chosen)))]
    for name in sorted(chosen, key=lambda s: weights.get(s, 5), reverse=True):
        group = min(groups, key=lambda g: sum(weights.get(s, 5) for s in g))
        group.append(name)
    for i, group in enumerate(groups):
        tasks.append((profile, i, sorted(group, key=names.index)))
if not tasks:
    tasks = [(profiles[0], 0, [])]
tasks.sort(key=lambda t: sum(weights.get(s, 5) for s in t[2]), reverse=True)

tracked = subprocess.check_output(["git", "ls-files", "-co", "--exclude-standard", "-z"], cwd=root).split(b"\0")
started = time.monotonic()
interrupted = threading.Event()
for sig in (signal.SIGINT, signal.SIGTERM):
    signal.signal(sig, lambda *_: interrupted.set())


def run(task):
    if interrupted.is_set():
        return 1
    profile, index, group = task
    name = f"{profile}-{index}"
    work = out / "workers" / name
    shutil.rmtree(work, ignore_errors=True)
    work.mkdir(parents=True)
    for raw in tracked:
        if not raw:
            continue
        rel = Path(os.fsdecode(raw))
        src = root / rel
        if not src.is_file():
            continue
        dst = work / rel
        dst.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(src, dst)
    subprocess.run(["git", "init", "--quiet", str(work)], check=True)
    (work / ".git/info/exclude").write_text("home/\n")
    os.symlink(root / "target", work / "target")
    shutil.copytree(root / "tests/.state", work / "tests/.state",
                    ignore=shutil.ignore_patterns("e2e", "bin"))
    binaries = root / "tests/.state/bin"
    copy = os.link if binaries.stat().st_dev == work.stat().st_dev else shutil.copy2
    shutil.copytree(binaries, work / "tests/.state/bin", symlinks=True, copy_function=copy)
    home = work / "home"
    home.mkdir()
    for directory in (".cache", ".cargo", ".rustup", ".local"):
        source = Path.home() / directory
        if source.exists():
            os.symlink(source, home / directory)
    env = dict(os.environ, VP_E2E_WORKER="1", VP_E2E_NAMESPACED="0" if index == "native" else "1", HOME=str(home),
               XDG_CONFIG_HOME=str(home / ".config"), XDG_CACHE_HOME=str(home / ".cache"))
    uid, gid = os.getuid(), os.getgid()
    launch = 'ip link set lo up; mount -t tmpfs tmpfs /tmp; touch "$1/ready"; read -r _ <"$1/go"; shift; exec unshare --user --map-user="$1" --map-group="$2" "${@:3}"'
    os.mkfifo(work / "go")
    log = out / f"{name}.log"
    netlog = out / f"{name}.network.log"
    ns = net = None
    try:
        with log.open("w") as stream, netlog.open("w") as network:
            command = ["bash", "tests/e2e.sh", profile, *group, "leak"]
            if index != "native":
                command = ["unshare", "-Urnmpf", "--kill-child=SIGKILL", "bash", "-ec", launch, "worker", str(work), str(uid), str(gid), *command]
            ns = subprocess.Popen(command,
                                  cwd=work, env=env, stdout=stream, stderr=subprocess.STDOUT)
            deadline = time.monotonic() + 10
            while index != "native" and not (work / "ready").exists():
                if ns.poll() is not None or time.monotonic() > deadline or interrupted.is_set():
                    raise RuntimeError("namespace setup failed")
                time.sleep(0.02)
            if index != "native":
                read, write = os.pipe()
                try:
                    net = subprocess.Popen(["slirp4netns", "--configure", "--disable-host-loopback", "--ready-fd", str(write),
                                            str(ns.pid), "tap0"], pass_fds=(write,), stdout=network, stderr=subprocess.STDOUT)
                    os.close(write)
                    if not select.select([read], [], [], 10)[0] or not os.read(read, 1):
                        raise RuntimeError("slirp4netns setup failed")
                finally:
                    os.close(read)
                with (work / "go").open("w") as ready:
                    ready.write("go\n")
            while ns.poll() is None:
                if interrupted.wait(0.1):
                    raise RuntimeError("interrupted")
            code = ns.returncode
        section_log = work / f"tests/.state/e2e/{profile}.log"
        if section_log.exists():
            shutil.copy2(section_log, out / f"{name}.sections.log")
            lines = section_log.read_text().splitlines()
            for line in lines:
                if line.startswith(("FAIL", "SKIP")) or "section " in line:
                    print(f"{name}: {line}", flush=True)
            print(f"{name}: {sum(l.startswith('PASS') for l in lines)} passed, {sum(l.startswith('FAIL') for l in lines)} failed, {sum(l.startswith('SKIP') for l in lines)} skipped", flush=True)
        broker_log = work / f"tests/.state/e2e/{profile}.broker.log"
        if broker_log.exists():
            shutil.copy2(broker_log, out / f"{name}.broker.log")
        audit_log = work / "tests/.state/audit.log"
        if audit_log.exists():
            shutil.copy2(audit_log, out / f"{name}.audit.log")
        print(f"{name}: exit {code}; sections {' '.join(group)}", flush=True)
        return code
    except Exception as error:
        print(f"FAIL {name}: {error}; see {log} and {netlog}", flush=True)
        return 1
    finally:
        for process in (ns, net):
            if process is not None and process.poll() is None:
                process.terminate()
                try:
                    process.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait()
        shutil.rmtree(work)


with concurrent.futures.ThreadPoolExecutor(max_workers=jobs) as pool:
    codes = list(pool.map(run, tasks))
print(f"parallel e2e: {time.monotonic() - started:.2f} s; {len(tasks)} isolated workers; {sum(c != 0 for c in codes)} failed")
sys.exit(any(codes))
