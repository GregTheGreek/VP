#!/usr/bin/env bash
set -euo pipefail
repo=$(cd "$(dirname "$0")/.." && pwd)
out=${1:-$repo/target/dist}
rust=1.100.0
zig=0.17.1
zigbuild=0.24.1
declare -A zig_sha=(
  [x86_64]=3581863e3cbcfd0fce0efc682ce7e9e93da96668a977791d356a26d2a7e9b17a
  [aarch64]=a1546d5646eb184437918d6635ca6b762a0e889eac09cef720ee7a1ed3fe7795
)
declare -A targets=(
  [linux-x86_64]=x86_64-unknown-linux-musl
  [linux-aarch64]=aarch64-unknown-linux-musl
  [darwin-arm64]=aarch64-apple-darwin
  [darwin-x86_64]=x86_64-apple-darwin
)
cache=${XDG_CACHE_HOME:-$HOME/.cache}/vp-build
mkdir -p "$cache" "$out"
log=$cache/build.log
: >"$log"
quiet() { "$@" >>"$log" 2>&1 || { echo "failed: $*" >&2; tail -20 "$log" >&2; exit 1; }; }

[[ -f $HOME/.cargo/env ]] && source "$HOME/.cargo/env"
if ! command -v rustup >/dev/null; then
  echo "installing rustup (no default toolchain) for $(id -un)"
  curl -sSf --retry 5 https://sh.rustup.rs | quiet sh -s -- -y -q --profile minimal --default-toolchain none
  source "$HOME/.cargo/env"
fi
quiet rustup toolchain install "$rust" --profile minimal --target "$(IFS=,; echo "${targets[*]}")"
export RUSTUP_TOOLCHAIN=$rust

arch=$(uname -m)
[[ -n ${zig_sha[$arch]:-} ]] || { echo "build-dist.sh runs on Linux x86_64 or aarch64, not $(uname -sm)" >&2; exit 1; }
zdir=$cache/zig-$arch-$zig
if [[ ! -x $zdir/zig ]]; then
  echo "downloading zig $zig"
  curl -sSfL --retry 5 -o "$cache/zig.tar.xz" "https://ziglang.org/download/$zig/zig-$arch-linux-$zig.tar.xz"
  [[ "$(sha256sum "$cache/zig.tar.xz" | cut -d' ' -f1)" == "${zig_sha[$arch]}" ]] ||
    { echo "zig $zig: checksum mismatch" >&2; exit 1; }
  rm -rf "$zdir" && mkdir -p "$zdir" && tar -xJf "$cache/zig.tar.xz" -C "$zdir" --strip-components=1 && rm "$cache/zig.tar.xz"
fi
zbdir=$cache/cargo-zigbuild-$zigbuild
if [[ ! -x $zbdir/bin/cargo-zigbuild ]]; then
  echo "building cargo-zigbuild $zigbuild"
  quiet cargo install --quiet --locked --root "$zbdir" cargo-zigbuild --version "$zigbuild"
fi
export PATH="$zdir:$zbdir/bin:$PATH"

export CARGO_TARGET_DIR=$repo/target/dist-build
export RUSTFLAGS="--remap-path-prefix=${CARGO_HOME:-$HOME/.cargo}=/cargo --remap-path-prefix=$repo=/vp"
rm -f "$out"/vp-* "$out/SHA256SUMS"
for name in "${!targets[@]}"; do
  echo "building vp-$name"
  quiet cargo zigbuild --quiet --release --locked --manifest-path "$repo/Cargo.toml" --target "${targets[$name]}" --bin vp --bin vp-machine
  cp "$CARGO_TARGET_DIR/${targets[$name]}/release/vp-machine" "$out/vp-$name"
  cp "$CARGO_TARGET_DIR/${targets[$name]}/release/vp" "$out/vp-broker-$name"
  [[ $name != darwin-* ]] || for f in "$out/vp-$name" "$out/vp-broker-$name"; do quiet python3 -I - "$f" <<'EOF'
import hashlib, struct, sys
LC_UUID = 0x1B
LC_CODE_SIGNATURE = 0x1D


def as_rfc4122_v3_uuid(u):
    u[6] = u[6] & 0x0F | 0x30; u[8] = u[8] & 0x3F | 0x80
    return u


path = sys.argv[1]
d = bytearray(open(path, "rb").read())
assert struct.unpack_from("<I", d, 0)[0] == 0xFEEDFACF, "not a 64-bit Mach-O"
uuid = sig = None
off = 32
for _ in range(struct.unpack_from("<I", d, 16)[0]):
    cmd, size = struct.unpack_from("<II", d, off)
    if cmd == LC_UUID: uuid = off + 8
    if cmd == LC_CODE_SIGNATURE: sig = struct.unpack_from("<I", d, off + 8)[0]
    off += size
assert uuid, "no LC_UUID"
d[uuid:uuid + 16] = bytes(16)
d[uuid:uuid + 16] = as_rfc4122_v3_uuid(bytearray(hashlib.sha256(d[:sig or len(d)]).digest()[:16]))
if sig is None:
    open(path, "wb").write(d)
    sys.exit()
magic, _, count = struct.unpack_from(">III", d, sig)
assert magic == 0xFADE0CC0 and count == 1, "not a linker-made ad-hoc signature"
cd = sig + struct.unpack_from(">I", d, sig + 16)[0]
assert struct.unpack_from(">I", d, cd)[0] == 0xFADE0C02
hash_off, _, n_special, n_code, limit = struct.unpack_from(">IIIII", d, cd + 16)
hash_size, hash_type, _, page_shift = struct.unpack_from(">BBBB", d, cd + 36)
assert n_special == 0 and hash_size == 32 and hash_type == 2 and limit == sig, "unexpected code directory"
page = 1 << page_shift
for i in range(n_code):
    h = cd + hash_off + 32 * i
    d[h:h + 32] = hashlib.sha256(d[i * page:min((i + 1) * page, limit)]).digest()
open(path, "wb").write(d)
EOF
  done
done
(cd "$out" && for name in "${!targets[@]}"; do sha256sum "vp-$name"; done | sort -k2 >SHA256SUMS && cat SHA256SUMS)
