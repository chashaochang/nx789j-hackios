#!/usr/bin/env python3
"""
Inject LC_LOAD_WEAK_DYLIB (/redwood/lib/RedwoodMtlbCompat.dylib) into a RedwoodMetal
Mach-O bundle binary and optionally relax metal2vulkan-air's omitted-MDSZ version check
from `< (2, 2)` to `<= (2, 2)`, then ad-hoc sign with Procursus ldid.
"""
import argparse
import shutil
import struct
import subprocess
from pathlib import Path

LC_SEGMENT_64 = 0x19
LC_LOAD_WEAK_DYLIB = 0x80000018
COMPAT_DYLIB_PATH = b"/redwood/lib/RedwoodMtlbCompat.dylib\x00"


def find_first_section_offset(b: bytes, ncmds: int) -> int:
    off = 32
    first = 1 << 30
    for _ in range(ncmds):
        cmd, csz = struct.unpack_from("<II", b, off)
        if cmd == LC_SEGMENT_64:
            nsects = struct.unpack_from("<I", b, off + 64)[0]
            for s in range(nsects):
                soff = struct.unpack_from("<I", b, off + 72 + s * 80 + 48)[0]
                if 0 < soff < first:
                    first = soff
        off += csz
    return first


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("input", type=Path, help="Original RedwoodMetal binary")
    ap.add_argument("output", type=Path, help="Output patched & signed RedwoodMetal binary")
    ap.add_argument("--ldid", default="ldid", help="Path to Procursus ldid")
    ap.add_argument(
        "--patch-mdsz-offset",
        type=lambda s: int(s, 0),
        default=None,
        help="Optional file offset of `b.lo` (0x54000663 -> 0x54000669) for MTLB v2.2 omitted MDSZ (e.g. 0xaad364 on v76)",
    )
    args = ap.parse_args()

    b = bytearray(args.input.read_bytes())
    magic, _, _, _, ncmds, sizeofcmds, _, _ = struct.unpack_from("<IIIIIIII", b, 0)
    assert magic == 0xfeedfacf, "Expected 64-bit Mach-O"

    if args.patch_mdsz_offset is not None:
        w = struct.unpack_from("<I", b, args.patch_mdsz_offset)[0]
        assert w == 0x54000663, f"Unexpected instruction at {hex(args.patch_mdsz_offset)}: {hex(w)}"
        struct.pack_into("<I", b, args.patch_mdsz_offset, 0x54000669)
        print(f"Patched {hex(args.patch_mdsz_offset)}: 0x54000663 (b.lo) -> 0x54000669 (b.ls)")

    if COMPAT_DYLIB_PATH[:-1] not in b[:32 + sizeofcmds]:
        first_sect = find_first_section_offset(b, ncmds)
        cmdsize = (24 + len(COMPAT_DYLIB_PATH) + 7) & ~7
        ins_off = 32 + sizeofcmds
        assert ins_off + cmdsize <= first_sect, "Insufficient Mach-O header padding"
        assert all(x == 0 for x in b[ins_off:ins_off + cmdsize]), "Non-zero header padding"

        lc = bytearray(cmdsize)
        struct.pack_into("<IIIIII", lc, 0, LC_LOAD_WEAK_DYLIB, cmdsize, 24, 2, 0x00010000, 0x00010000)
        lc[24:24 + len(COMPAT_DYLIB_PATH)] = COMPAT_DYLIB_PATH
        b[ins_off:ins_off + cmdsize] = lc
        struct.pack_into("<II", b, 16, ncmds + 1, sizeofcmds + cmdsize)
        print(f"Injected LC_LOAD_WEAK_DYLIB ({cmdsize} B) at {hex(ins_off)}")

    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_bytes(b)
    if shutil.which(args.ldid) or Path(args.ldid).is_file():
        subprocess.run(
            [args.ldid, "-Cadhoc", "-Hsha256", "-S", "-Icom.apple.RedwoodMetal", str(args.output)],
            check=True,
        )
        print(f"Signed {args.output} with {args.ldid}")


if __name__ == "__main__":
    main()
