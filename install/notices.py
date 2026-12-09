#!/usr/bin/env python3
import html.parser
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
LICENSE_NAME = re.compile(r"^(LICEN[CS]E|COPYING)([-._].*)?$", re.I)
NOTICE_NAME = re.compile(r"^(NOTICE|PATENTS)([-._].*)?$", re.I)
RULE = "=" * 78


def setting(path, name):
    m = re.search(rf"^\s*{name}=(\S+)", (REPO / path).read_text(), re.M)
    return m.group(1)


def go_binary():
    version = setting("iron-proxy/build.sh", "GO_VERSION")
    cached = Path.home() / f".cache/vp/go{version}/bin/go"
    if cached.exists():
        return str(cached)
    sys.exit(f"go {version} is not in {cached.parent}: run iron-proxy/build.sh first")


def modules(go, binary):
    out = subprocess.run([go, "version", "-m", binary], check=True, capture_output=True, text=True).stdout
    deps = []
    for line in out.splitlines():
        f = line.split()
        if f[:1] == ["dep"]:
            deps.append([f[1], f[2]])
        elif f[:1] == ["=>"]:
            deps[-1] = [f[1], f[2]]
    return out.splitlines()[0].split()[-1], sorted(deps)


def download(go, path, version, scratch):
    env = dict(os.environ, GOFLAGS="-mod=mod", GO111MODULE="on", GOTOOLCHAIN="local")
    out = subprocess.run([go, "mod", "download", "-json", f"{path}@{version}"],
                         check=True, capture_output=True, text=True, cwd=scratch, env=env).stdout
    return Path(json.loads(out)["Dir"])


def squash(text):
    return re.sub(r"\s+", " ", text).strip().lower()


def apache_only(text):
    s = squash(text)
    if not s.startswith("apache license version 2.0, january 2004") and "apache license version 2.0, january 2004" not in s[:300]:
        return False
    tail = s.split("end of terms and conditions", 1)
    if len(tail) < 2:
        return False
    rest = tail[1]
    if "appendix: how to apply" in rest:
        rest = rest.split("limitations under the license.", 1)[-1]
    return len(re.sub(r"copyright [^.]*", "", rest).strip()) < 120


def mpl_only(text):
    s = re.sub(r"[^a-z0-9]", "", text.lower())
    start = s.find("mozillapubliclicenseversion20")
    return 0 <= start < 200 and s.endswith("asdefinedbythemozillapubliclicensev20")


def fold_apache(text):
    parts = re.split(r"(?m)^( {16}[A-Za-z0-9._-]+\n)", text)
    out = [parts[0]]
    for header, body in zip(parts[1::2], parts[2::2]):
        chunks = re.split(r"(?m)^(📦 .*\n)", body, maxsplit=1)
        notice = chunks[0]
        if apache_only(notice):
            rights = "".join(f"{r}\n" for r in copyright_lines(notice))
            notice = f"\n{rights}Apache License, Version 2.0 (text in section 4)\n\n"
        out.append(header + notice + "".join(chunks[1:]))
    return "".join(out)


def copyright_lines(text):
    return sorted({l.strip() for l in text.splitlines()
                   if re.match(r"^\s*copyright\s+(\(c\)|©|\d{4})", l, re.I) and "[yyyy]" not in l.lower()})


def crates():
    targets = ["x86_64-unknown-linux-musl", "aarch64-unknown-linux-musl", "aarch64-apple-darwin", "x86_64-apple-darwin"]
    out = subprocess.run(["cargo", "tree", "-e", "normal", "--prefix", "none", "--format", "{p}\t{l}",
                          *[a for t in targets for a in ("--target", t)], "--manifest-path", str(REPO / "Cargo.toml")],
                         check=True, capture_output=True, text=True).stdout
    meta = json.loads(subprocess.run(["cargo", "metadata", "--format-version", "1", "--manifest-path", str(REPO / "Cargo.toml")],
                                     check=True, capture_output=True, text=True).stdout)
    dirs = {(p["name"], p["version"]): Path(p["manifest_path"]).parent for p in meta["packages"] if p["source"]}
    found = set()
    for line in out.splitlines():
        spec, _, lic = line.removesuffix(" (*)").partition("\t")
        name, _, version = spec.partition(" v")
        version = version.split(" ")[0]
        if (name, version) in dirs:
            found.add((name, version, lic))
    return [(n, v, l, dirs[(n, v)]) for n, v, l in sorted(found)]


def proxy_url(path, version):
    esc = re.sub(r"[A-Z]", lambda m: "!" + m.group(0).lower(), path)
    return f"https://proxy.golang.org/{esc}/@v/{version}.zip"


class Text(html.parser.HTMLParser):
    def __init__(self):
        super().__init__()
        self.parts = []

    def handle_data(self, data):
        self.parts.append(data)

    def handle_starttag(self, tag, attrs):
        if tag in ("p", "br", "li", "h1", "h2", "h3", "h4", "pre", "div", "tr"):
            self.parts.append("\n")


def html_text(path):
    p = Text()
    p.feed(path.read_text())
    lines = [l.rstrip() for l in "".join(p.parts).splitlines()]
    return re.sub(r"\n{3,}", "\n\n", "\n".join(lines)).strip()


def section(title, body):
    return f"{RULE}\n{title}\n{RULE}\n\n{body.strip()}\n\n"


def main():
    binary = sys.argv[1] if len(sys.argv) > 1 else sys.exit("usage: notices.py <iron-proxy binary> > THIRD_PARTY_NOTICES")
    go = go_binary()
    goversion, deps = modules(go, binary)
    tag = setting("iron-proxy/build.sh", "TAG")
    rust = setting("install/build-dist.sh", "rust")
    zig = setting("install/build-dist.sh", "zig")
    patches = sorted(p.name for p in (REPO / "iron-proxy/patches").glob("*.patch"))

    apache, mpl, full, notices = [], [], [], []
    apache_text = mpl_text = None
    with tempfile.TemporaryDirectory() as scratch:
        for path, version in deps:
            d = download(go, path, version, scratch)
            files = sorted(f for f in os.listdir(d) if (d / f).is_file())
            texts = [(f, (d / f).read_text(errors="replace")) for f in files if LICENSE_NAME.match(f)]
            if not texts:
                sys.exit(f"{path}@{version} has no licence file in {d}")
            for f in files:
                if NOTICE_NAME.match(f):
                    notices.append((f"{path} {version}: {f}", (d / f).read_text(errors="replace")))
            name = f"{path} {version}"
            if len(texts) == 1 and apache_only(texts[0][1]):
                apache.append((name, copyright_lines(texts[0][1])))
                apache_text = apache_text or texts[0][1]
            elif len(texts) == 1 and mpl_only(texts[0][1]):
                mpl.append((name, proxy_url(path, version)))
                mpl_text = mpl_text or texts[0][1]
            else:
                full.extend((f"{name}: {f}", t) for f, t in texts)

    goroot = Path(subprocess.run([go, "env", "GOROOT"], check=True, capture_output=True, text=True).stdout.strip())
    sysroot = subprocess.run([shutil.which("rustup") or str(Path.home() / ".cargo/bin/rustup"), "run", rust, "rustc", "--print", "sysroot"],
                             check=True, capture_output=True, text=True).stdout.strip()
    cache = Path(os.environ.get("XDG_CACHE_HOME") or Path.home() / ".cache") / "vp-build"
    musl = next(cache.glob(f"zig-*-{zig}/lib/libc/musl/COPYRIGHT"), None) or sys.exit(f"no musl COPYRIGHT under {cache}: run install/build-dist.sh first")

    out = []
    out.append(
        "THIRD_PARTY_NOTICES for the vp release builds\n\n"
        "vp's own code is under the Apache License, Version 2.0 (LICENSE). The release binaries also contain the third-party\n"
        "software below, under its own licences. Generated by install/notices.py from the\n"
        "shipped iron-proxy binary and the toolchains install/release.sh builds with.\n\n"
        "Contents\n"
        "  1. iron-proxy (iron-proxy-darwin-*, and the iron-proxy the Linux broker builds)\n"
        "  2. Go modules and the Go standard library inside iron-proxy\n"
        "  3. The Rust standard library, crates and musl inside vp-*\n"
        "  4. Apache License 2.0\n"
        "  5. Mozilla Public License 2.0\n\n")
    out.append(section("1. iron-proxy", (
        f"iron-proxy {tag}, https://github.com/paradigmxyz/iron-proxy\n"
        "Copyright 2025 The iron-proxy Authors\n"
        "Licensed under the Apache License, Version 2.0 (section 4 below).\n\n"
        "The iron-proxy in these releases is modified. The changes are the patches in\n"
        f"iron-proxy/patches of this repository, applied in order to tag {tag}:\n"
        + "".join(f"  {p}\n" for p in patches))))

    body = [f"Built with Go {goversion.removeprefix('go')}.\n"]
    body.append(f"\n--- The Go standard library ({goversion}): LICENSE\n\n{(goroot / 'LICENSE').read_text().strip()}\n")
    if (goroot / "PATENTS").exists():
        body.append(f"\n--- The Go standard library ({goversion}): PATENTS\n\n{(goroot / 'PATENTS').read_text().strip()}\n")
    body.append("\n--- Modules under the Apache License, Version 2.0 (text in section 4)\n\n")
    for name, rights in apache:
        body.append(f"  {name}\n" + "".join(f"      {r}\n" for r in rights))
    body.append("\n--- Modules under the Mozilla Public License, Version 2.0 (text in section 5),\n"
                "unmodified; the source of each is available at the URL beside it\n\n")
    for name, url in mpl:
        body.append(f"  {name}\n      {url}\n")
    for name, text in full:
        body.append(f"\n--- {name}\n\n{text.strip()}\n")
    for name, text in notices:
        body.append(f"\n--- {name}\n\n{text.strip()}\n")
    out.append(section("2. Go modules inside iron-proxy", "".join(body)))

    crate_text = []
    for name, version, lic, d in crates():
        files = sorted(f for f in os.listdir(d) if (d / f).is_file() and LICENSE_NAME.match(f))
        if not files:
            sys.exit(f"crate {name} {version} has no licence file in {d}")
        for f in files:
            text = (d / f).read_text(errors="replace")
            if apache_only(text):
                apache_text = apache_text or text
                rights = "".join(f"{r}\n" for r in copyright_lines(text))
                crate_text.append(f"--- crate {name} {version} ({lic}): {f}\n\n{rights}Apache License, Version 2.0 (text in section 4)\n\n")
            else:
                crate_text.append(f"--- crate {name} {version} ({lic}): {f}\n\n{text.strip()}\n\n")
    out.append(section("3. The Rust standard library, crates and musl inside vp-*", (
        f"vp is built with Rust {rust}. The Rust standard library is licensed under the Apache\n"
        "License 2.0 or the MIT license, at your option, with the exceptions below.\n\n"
        f"--- Rust {rust}: COPYRIGHT-library\n\n{fold_apache(html_text(Path(sysroot) / 'share/doc/rust/COPYRIGHT-library.html'))}\n\n"
        "The crates vp links, each under the licence its own files give:\n\n"
        + "".join(crate_text) +
        f"--- musl, statically linked into vp-linux-* and vp-broker-linux-* (from zig {zig}): COPYRIGHT\n\n"
        f"{musl.read_text().strip()}\n\n"
        "--- Fonts embedded in the owner page of vp-* (crates/vp/src/ui/fonts), SIL Open Font License 1.1\n\n"
        + "\n\n".join(f"{f.stem}:\n\n{f.read_text().strip()}" for f in sorted((REPO / "crates/vp/src/ui/fonts").glob("*-OFL.txt"))) + "\n")))
    out.append(section("4. Apache License, Version 2.0", apache_text or ""))
    out.append(section("5. Mozilla Public License, Version 2.0", mpl_text or ""))
    sys.stdout.write("".join(out).rstrip() + "\n")


main()
