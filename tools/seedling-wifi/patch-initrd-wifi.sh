#!/usr/bin/env bash
# patch-initrd-wifi.sh — swap files inside an initramfs-tools initrd without
# the build container (this project's Wi-Fi initrd, or any [early cpio,
# uncompressed][main cpio, zstd] initrd of the same shape).
#
# usage: patch-initrd-wifi.sh IN_INITRD OUT_INITRD SRC:DST [SRC:DST ...]
#
# The same method as this repo's rescue-initrd patching (learned the hard
# way, 2026-11-17): the early segment is kept byte-identical incl. the
# padding. The main segment is extracted, the named files replaced, and
# repacked with GNU cpio (-H newc -R 0:0) — NEVER hand-emit cpio headers (an
# archive every tool accepted was refused by the kernel's initramfs unpacker
# with a silently partial rootfs: "No working init found"). The repacked
# main segment is zstd-compressed again (the layout the kernel accepted
# before).
#
# Why this exists HERE: it is the documented fallback for refreshing an
# existing Wi-Fi initrd (current script + a current testenv CA) when the
# m1build container cannot start. Rebuild properly with
# `klh-seedling-wifi.sh build-initrd` once the container is recreated;
# this keeps one implementation meanwhile.
#
# Second consumer: the uefi-spike TCU kit (tools/physical/iter10/) wraps
# out-dogfood/initrd-wifi.img through THIS script — one implementation, the
# kit never carries its own copy (uefi-spike docs/PHYSICAL-X280.md).
set -euo pipefail
IN=${1:?input initrd}
OUT=${2:?output initrd}
shift 2
[ $# -ge 1 ] || { echo "usage: $0 IN OUT SRC:DST [SRC:DST ...]" >&2; exit 2; }
for t in cpio zstd python3; do
	command -v "$t" >/dev/null || { echo "need $t" >&2; exit 1; }
done
TMP=$(mktemp -d "${TMPDIR:-/tmp}/tcu-initrd-patch.XXXXXX")
trap 'rm -rf "$TMP"' EXIT

# split: early segment (kept), main segment (zstd) — walk the cpio headers
python3 - "$IN" "$TMP" <<'PY'
import sys
src, tmp = sys.argv[1], sys.argv[2]
data = open(src, "rb").read()
pos = 0
while data[pos:pos+6] in (b"070701", b"070702"):
    hdr = data[pos:pos+110]
    filesize = int(hdr[54:62], 16); namesize = int(hdr[94:102], 16)
    name = data[pos+110:pos+110+namesize-1]
    pos += 110 + namesize; pos = (pos + 3) & ~3
    pos += filesize; pos = (pos + 3) & ~3
    if name == b"TRAILER!!!":
        break
z = data.find(b"\x28\xb5\x2f\xfd", pos)
assert z >= 0, "no zstd magic after the early segment"
open(f"{tmp}/early.bin", "wb").write(data[:z])
open(f"{tmp}/main.cpio.zst", "wb").write(data[z:])
print(f"early={z} bytes main_zst={len(data)-z} bytes")
PY

mkdir -p "$TMP/root"
zstd -dc "$TMP/main.cpio.zst" | (cd "$TMP/root" && cpio -idm --quiet)
swapped=0
for pair in "$@"; do
	src=${pair%%:*}; dst=${pair#*:}
	[ -f "$src" ] || { echo "missing source $src" >&2; exit 1; }
	[ -e "$TMP/root/$dst" ] && echo "replacing $dst" || echo "adding $dst (was not in the initrd)"
	mkdir -p "$TMP/root/$(dirname "$dst")"
	cp "$src" "$TMP/root/$dst"
	chmod 0755 "$TMP/root/$dst" 2>/dev/null || true
	swapped=$((swapped + 1))
done
# repack: GNU cpio, newc, owned by root — sorted for reproducibility
# GNU cpio copy-out reads a NEWLINE-separated name list (a NUL-separated list
# became one giant "name" → an empty archive: found 2026-12-28, 512 bytes)
(cd "$TMP/root" && find . | LC_ALL=C sort | cpio -o -H newc -R 0:0 --quiet) | zstd -q -19 -o "$TMP/main.new.zst"
[ "$(stat -c %s "$TMP/main.new.zst")" -gt 1000000 ] || { echo "repacked main segment is implausibly small" >&2; exit 1; }
echo "repacked: $(cd "$TMP/root" && find . | wc -l) entries"
cat "$TMP/early.bin" "$TMP/main.new.zst" > "$OUT"
echo "wrote $OUT ($(stat -c %s "$OUT") bytes, $swapped file(s) swapped)"
