import hashlib
import struct
import sys

LC_SEGMENT_64 = 0x19
LC_SYMTAB = 0x2
LC_DYSYMTAB = 0xB
LC_CODE_SIGNATURE = 0x1D
LINKEDIT_DATA_COMMANDS = {0x1E, 0x26, 0x29, 0x2B, 0x2E, 0x33, 0x34}
HEADER_SIZE = 32


def without_signature(data):
    d = bytearray(data)
    if struct.unpack_from("<I", d, 0)[0] != 0xFEEDFACF:
        raise SystemExit("not a 64-bit Mach-O")
    ncmds, sizeofcmds = struct.unpack_from("<II", d, 16)
    commands, off = [], HEADER_SIZE
    for _ in range(ncmds):
        cmd, size = struct.unpack_from("<II", d, off)
        commands.append((cmd, off, size))
        off += size
    content_end, linkedit, signature = 0, None, None
    for cmd, at, size in commands:
        if cmd == LC_CODE_SIGNATURE:
            signature = (at, size, struct.unpack_from("<I", d, at + 8)[0])
        elif cmd == LC_SYMTAB:
            symoff, nsyms, stroff, strsize = struct.unpack_from("<IIII", d, at + 8)
            content_end = max(content_end, symoff + 16 * nsyms, stroff + strsize)
        elif cmd == LC_DYSYMTAB:
            indirectsymoff, nindirectsyms = struct.unpack_from("<II", d, at + 56)
            content_end = max(content_end, indirectsymoff + 4 * nindirectsyms)
        elif cmd in LINKEDIT_DATA_COMMANDS:
            dataoff, datasize = struct.unpack_from("<II", d, at + 8)
            content_end = max(content_end, dataoff + datasize)
        elif cmd == LC_SEGMENT_64 and d[at + 8:at + 24].rstrip(b"\0") == b"__LINKEDIT":
            linkedit = at
    if linkedit is None:
        raise SystemExit("no __LINKEDIT segment")
    end = signature[2] if signature else len(d)
    if any(d[content_end:end]):
        raise SystemExit("bytes between the last __LINKEDIT data and the signature are not zero")
    del d[content_end:]
    if signature:
        at, size, _ = signature
        tail = HEADER_SIZE + sizeofcmds
        d[at:tail] = d[at + size:tail] + bytes(size)
        linkedit -= size if linkedit > at else 0
        struct.pack_into("<II", d, 16, ncmds - 1, sizeofcmds - size)
    fileoff = struct.unpack_from("<Q", d, linkedit + 40)[0]
    struct.pack_into("<QQQ", d, linkedit + 32, 0, fileoff, content_end - fileoff)
    return bytes(d)


def main():
    if len(sys.argv) == 2:
        print(hashlib.sha256(without_signature(open(sys.argv[1], "rb").read())).hexdigest())
        return
    if len(sys.argv) != 3:
        raise SystemExit("usage: macho-unsigned.py FILE (sha256 without its signature) | macho-unsigned.py SIGNED BUILT (same code?)")
    a, b = (without_signature(open(p, "rb").read()) for p in sys.argv[1:])
    if a != b:
        raise SystemExit(f"{sys.argv[1]} and {sys.argv[2]} differ beyond their code signatures")


main()
