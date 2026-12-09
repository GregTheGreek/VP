import argparse
import gzip
import hashlib
import io
import os
import struct
import zlib
from xml.sax.saxutils import escape, quoteattr


def cpio_odc(root):
    out, ino = io.BytesIO(), 0

    def entry(name, mode, data=b""):
        nonlocal ino
        ino += 1
        name_bytes = name.encode() + b"\0"
        out.write(b"070707" + b"".join(b"%06o" % v for v in (0, ino, mode, 0, 0, 1, 0)))
        out.write(b"%011o%06o%011o" % (0, len(name_bytes), len(data)) + name_bytes + data)

    entry(".", 0o40755)
    for path, dirs, files in os.walk(root):
        dirs.sort()
        rel = os.path.relpath(path, root)
        prefix = "." if rel == "." else "./" + rel
        if rel != ".":
            entry(prefix, 0o40755)
        for f in sorted(files):
            full = os.path.join(path, f)
            mode = 0o100755 if os.stat(full).st_mode & 0o111 else 0o100644
            entry(f"{prefix}/{f}", mode, open(full, "rb").read())
    entry("TRAILER!!!", 0)
    return out.getvalue()


def xar(tree, created):
    heap, ids = [hashlib.sha1().digest()], iter(range(1, 1 << 20))
    offset = 20

    def toc(entries):
        nonlocal offset
        xml = []
        for name, value in entries:
            if isinstance(value, list):
                xml.append(f'<file id="{next(ids)}"><name>{escape(name)}</name><type>directory</type><mode>0755</mode>{toc(value)}</file>')
                continue
            gzipped = value[:2] == b"\x1f\x8b"
            stored = value if gzipped else zlib.compress(value, 9)
            heap.append(stored)
            xml.append(
                f'<file id="{next(ids)}"><name>{escape(name)}</name><type>file</type><mode>0644</mode><data>'
                f"<length>{len(stored)}</length><offset>{offset}</offset><size>{len(value)}</size>"
                f'<encoding style="application/{"octet-stream" if gzipped else "x-gzip"}"/>'
                f'<archived-checksum style="sha1">{hashlib.sha1(stored).hexdigest()}</archived-checksum>'
                f'<extracted-checksum style="sha1">{hashlib.sha1(value).hexdigest()}</extracted-checksum>'
                "</data></file>"
            )
            offset += len(stored)
        return "".join(xml)

    files = toc(tree)
    text = (
        '<?xml version="1.0" encoding="UTF-8"?>\n<xar><toc>'
        '<checksum style="sha1"><offset>0</offset><size>20</size></checksum>'
        f"<creation-time>{created}</creation-time>{files}</toc></xar>"
    ).encode()
    packed = zlib.compress(text, 9)
    heap[0] = hashlib.sha1(packed).digest()
    return struct.pack(">IHHQQI", 0x78617221, 28, 1, len(packed), len(text), 1) + packed + b"".join(heap)


def main():
    p = argparse.ArgumentParser(description="Build an unsigned macOS product archive whose only content is SCRIPTS, run as root by Installer")
    p.add_argument("--identifier", required=True)
    p.add_argument("--version", required=True)
    p.add_argument("--title", required=True)
    p.add_argument("--min-os", required=True)
    p.add_argument("--created", required=True, help="creation time, such as 2026-12-03T00:00:00")
    p.add_argument("--resources", help="directory of Installer pages: welcome.html and conclusion.html")
    p.add_argument("scripts")
    p.add_argument("out")
    a = p.parse_args()
    if not os.access(os.path.join(a.scripts, "postinstall"), os.X_OK):
        raise SystemExit(f"{a.scripts}/postinstall is missing or not executable")
    ident, version = quoteattr(a.identifier), quoteattr(a.version)
    package_info = (
        f'<?xml version="1.0" encoding="utf-8"?>\n<pkg-info overwrite-permissions="true" relocatable="false" identifier={ident} '
        f'postinstall-action="none" version={version} format-version="2" auth="root">'
        '<scripts><postinstall file="./postinstall" timeout="900"/></scripts></pkg-info>\n'
    ).encode()
    pages = sorted(os.listdir(a.resources)) if a.resources else []
    page_refs = "".join(
        f'<{name[:-5]} file="{name}" mime-type="text/html"/>' for name in pages if name in ("welcome.html", "conclusion.html")
    )
    distribution = (
        '<?xml version="1.0" encoding="utf-8"?>\n<installer-gui-script minSpecVersion="2">'
        f"<title>{escape(a.title)}</title>{page_refs}"
        f'<allowed-os-versions><os-version min="{escape(a.min_os)}"/></allowed-os-versions>'
        '<options customize="never" require-scripts="true" hostArchitectures="x86_64,arm64"/>'
        '<domains enable_anywhere="false" enable_currentUserHome="false" enable_localSystem="true"/>'
        f'<choices-outline><line choice="default"><line choice={ident}/></line></choices-outline>'
        f'<choice id="default"/><choice id={ident} visible="false"><pkg-ref id={ident}/></choice>'
        f'<pkg-ref id={ident} version={version} onConclusion="none" installKBytes="0">#vp.pkg</pkg-ref>'
        "</installer-gui-script>\n"
    ).encode()
    scripts = gzip.compress(cpio_odc(a.scripts), 9, mtime=0)
    tree = [("Distribution", distribution), ("vp.pkg", [("PackageInfo", package_info), ("Scripts", scripts)])]
    if pages:
        tree.append(("Resources", [("en.lproj", [(n, open(os.path.join(a.resources, n), "rb").read()) for n in pages])]))
    with open(a.out, "wb") as f:
        f.write(xar(tree, a.created))


main()
