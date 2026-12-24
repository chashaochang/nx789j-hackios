#!/usr/bin/env python3
"""Atomically configure (or verify) NX789J `unixnu` partition geometry across all 5 source sites.

Prevents partial/mismatched edits across the 4-layer UFS write lock and ramdisk init:
  1. loader/loader.c
       BLOCK_NX_UNIXNU_FIRST, BLOCK_NX_UNIXNU_LAST, BLOCK_NX_UNIXNU_BLOCKS,
       BLOCK_NX_WRITE_END, _Static_assert(BLOCK_NX_ABS_WRITE_{FIRST,END}),
       BLOCK_NX_UNIXNU_UNIQ, and optional MAX_MEM_SIZE (--ram-gib)
  2. patches/xnu-12377/added/bsd/dev/redwood_ufs.c
       UFS_NX_WRITE_END, UFS_NX_UNIXNU_FIRST, UFS_NX_UNIXNU_BLOCKS, UFS_NX_VAR_END
  3. patches/xnu-12377/added/bsd/dev/redwood_ufshc.h
       UFSHC_NX_UNIXNU_FIRST, UFSHC_NX_VAR_REL_END
  4. patches/xnu-12377/added/bsd/dev/redwood_ufshc.c
       _Static_assert(UFSHC_NX_VAR_ABS_{FIRST,END}, UFSHC_NX_VAR_{BLOCKS,BYTES})
  5. userland/init.c
       HFSX_MAX_UFS_VAR_BLOCKS

Default tracked repository state matches upstream 512 GB / 32 GiB (`start_lba=115482368`,
`total_blocks=8388608`, `unique_guid=4FDF0D56-34E0-4CA0-8F16-1C0E3FC968A7`).
"""
from __future__ import annotations

import argparse
from dataclasses import dataclass
from pathlib import Path
import re
import sys

DEFAULT_REPO = Path(__file__).resolve().parents[2]
BLK = 4096
GIB_BLOCKS = (1024 * 1024 * 1024) // BLK  # 262,144 blocks of 4 KiB
MIB_BLOCKS = (1024 * 1024) // BLK         # 256 blocks of 4 KiB
WRITE_FIRST_BLOCKS = 14 * GIB_BLOCKS      # 3,670,016 (14.0 GiB RO APFS slot)
DEFAULT_VAR_CAP_BLOCKS = 4718592          # 18.0 GiB (upstream 32 GiB layout)
EXPANDED_VAR_CAP_BLOCKS = 33554432        # 128.0 GiB max HFSX /private/var cap
MIN_START_LBA = 1024                      # Refuse GPT header / early boot zone
MAX_SCSI10_LBA_END = 0x100000000          # Exclusive end must fit SCSI READ(10)/WRITE(10)
DEFAULT_UNIQUE_GUID = "4FDF0D56-34E0-4CA0-8F16-1C0E3FC968A7"

UUID_RE = re.compile(
    r"^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$"
)
EFI_GUID_RE = re.compile(
    r"\{\s*0x([0-9a-fA-F]{8})\s*,\s*0x([0-9a-fA-F]{4})\s*,\s*0x([0-9a-fA-F]{4})\s*,\s*"
    r"\{\s*(0x[0-9a-fA-F]{2}(?:\s*,\s*0x[0-9a-fA-F]{2}){7})\s*\}\s*\}"
)


@dataclass(frozen=True)
class Geometry:
    start_lba: int
    total_blocks: int
    unique_guid: str
    ram_gib: int | None = None

    @property
    def last_lba(self) -> int:
        return self.start_lba + self.total_blocks - 1

    @property
    def abs_write_first(self) -> int:
        return self.start_lba + WRITE_FIRST_BLOCKS

    @property
    def abs_write_end(self) -> int:
        return self.start_lba + self.total_blocks

    @property
    def var_blocks(self) -> int:
        return self.total_blocks - WRITE_FIRST_BLOCKS

    @property
    def var_bytes(self) -> int:
        return self.var_blocks * BLK

    @property
    def hfsx_max_blocks(self) -> int:
        return (
            DEFAULT_VAR_CAP_BLOCKS
            if self.var_blocks <= DEFAULT_VAR_CAP_BLOCKS
            else EXPANDED_VAR_CAP_BLOCKS
        )

    @property
    def max_mem_hex(self) -> str | None:
        if self.ram_gib is None:
            return None
        if self.ram_gib == 8:
            return "0x1F0000000ULL"
        if self.ram_gib == 12:
            return "0x340000000ULL"
        raise ValueError(f"Unsupported --ram-gib: {self.ram_gib} (allowed: 8, 12)")


def normalize_uuid(raw: str) -> str:
    val = raw.strip().upper()
    if not UUID_RE.fullmatch(val):
        raise ValueError(f"Invalid UUID format (expected 8-4-4-4-12 hex): {raw!r}")
    return val


def uuid_to_efi_guid_c(raw: str) -> str:
    u = normalize_uuid(raw).lower()
    p1, p2, p3, p4, p5 = u.split("-")
    tail = p4 + p5
    tail_bytes = ", ".join(f"0x{tail[i:i+2]}" for i in range(0, 16, 2))
    return f"{{ 0x{p1}, 0x{p2}, 0x{p3}, {{ {tail_bytes} }} }}"


def efi_guid_c_to_uuid(expr: str) -> str:
    m = EFI_GUID_RE.fullmatch(expr.strip())
    if not m:
        raise ValueError(f"Unrecognized efi_guid initializer: {expr!r}")
    p1, p2, p3 = m.group(1), m.group(2), m.group(3)
    bs = [b.strip().lower().removeprefix("0x") for b in m.group(4).split(",")]
    p4 = "".join(bs[:2])
    p5 = "".join(bs[2:])
    return f"{p1}-{p2}-{p3}-{p4}-{p5}".upper()


def validate_geometry(geo: Geometry) -> None:
    if geo.start_lba < MIN_START_LBA:
        raise ValueError(
            f"Refusing unsafe start_lba={geo.start_lba} (< {MIN_START_LBA}; overlaps GPT header/boot area)"
        )
    if geo.total_blocks <= WRITE_FIRST_BLOCKS:
        raise ValueError(
            f"total_blocks={geo.total_blocks} must exceed 14 GiB RO APFS slot ({WRITE_FIRST_BLOCKS})"
        )
    if geo.total_blocks % MIB_BLOCKS != 0:
        raise ValueError(
            f"total_blocks={geo.total_blocks} must be MiB-aligned (multiple of {MIB_BLOCKS} 4K blocks)"
        )
    if geo.var_blocks > EXPANDED_VAR_CAP_BLOCKS:
        raise ValueError(
            f"Writable /private/var size ({geo.var_blocks} blocks = {geo.var_blocks / GIB_BLOCKS:.2f} GiB) "
            f"exceeds 128 GiB HFSX safety cap ({EXPANDED_VAR_CAP_BLOCKS} blocks)"
        )
    if geo.abs_write_end >= MAX_SCSI10_LBA_END:
        raise ValueError(
            f"abs_write_end={geo.abs_write_end} exceeds 32-bit SCSI READ(10)/WRITE(10) LBA limit"
        )
    normalize_uuid(geo.unique_guid)


def _sub_exactly_one(text: str, pattern: str, repl: str, label: str) -> str:
    new_text, count = re.subn(pattern, repl, text, flags=re.MULTILINE)
    if count != 1:
        raise RuntimeError(f"Expected exactly 1 match for {label}, found {count}")
    return new_text


def _extract_int(text: str, pattern: str, label: str) -> int:
    matches = re.findall(pattern, text, flags=re.MULTILINE)
    if len(matches) != 1:
        raise RuntimeError(f"Expected exactly 1 match for {label}, found {len(matches)}")
    return int(matches[0], 0)


def _extract_str(text: str, pattern: str, label: str) -> str:
    matches = re.findall(pattern, text, flags=re.MULTILINE)
    if len(matches) != 1:
        raise RuntimeError(f"Expected exactly 1 match for {label}, found {len(matches)}")
    return matches[0]


def _target_paths(repo: Path) -> dict[str, Path]:
    return {
        "loader": repo / "loader/loader.c",
        "ufs": repo / "patches/xnu-12377/added/bsd/dev/redwood_ufs.c",
        "ufshc_h": repo / "patches/xnu-12377/added/bsd/dev/redwood_ufshc.h",
        "ufshc_c": repo / "patches/xnu-12377/added/bsd/dev/redwood_ufshc.c",
        "init": repo / "userland/init.c",
    }


def check_repo(repo: Path) -> dict[str, object]:
    paths = _target_paths(repo)
    for key, p in paths.items():
        if not p.is_file():
            raise FileNotFoundError(f"Missing required file ({key}): {p}")

    loader = paths["loader"].read_text(encoding="utf-8")
    ufs = paths["ufs"].read_text(encoding="utf-8")
    ufshc_h = paths["ufshc_h"].read_text(encoding="utf-8")
    ufshc_c = paths["ufshc_c"].read_text(encoding="utf-8")
    init = paths["init"].read_text(encoding="utf-8")

    l_first = _extract_int(loader, r"^#define\s+BLOCK_NX_UNIXNU_FIRST\s+(\d+)ULL\b", "BLOCK_NX_UNIXNU_FIRST")
    l_last = _extract_int(loader, r"^#define\s+BLOCK_NX_UNIXNU_LAST\s+(\d+)ULL\b", "BLOCK_NX_UNIXNU_LAST")
    l_blocks = _extract_int(loader, r"^#define\s+BLOCK_NX_UNIXNU_BLOCKS\s+(\d+)ULL\b", "BLOCK_NX_UNIXNU_BLOCKS")
    l_wfirst = _extract_int(loader, r"^#define\s+BLOCK_NX_WRITE_FIRST\s+(\d+)ULL\b", "BLOCK_NX_WRITE_FIRST")
    l_wend = _extract_int(loader, r"^#define\s+BLOCK_NX_WRITE_END\s+(\d+)ULL\b", "BLOCK_NX_WRITE_END")
    l_afirst = _extract_int(loader, r"^_Static_assert\(BLOCK_NX_ABS_WRITE_FIRST\s*==\s*(\d+)ULL,", "loader ABS_WRITE_FIRST assert")
    l_aend = _extract_int(loader, r"^_Static_assert\(BLOCK_NX_ABS_WRITE_END\s*==\s*(\d+)ULL,", "loader ABS_WRITE_END assert")
    l_guid_c = _extract_str(loader, r"^#define\s+BLOCK_NX_UNIXNU_UNIQ\s+(\{[^\n]+\})\s*$", "BLOCK_NX_UNIXNU_UNIQ")
    l_guid = efi_guid_c_to_uuid(l_guid_c)
    l_max_mem = _extract_int(loader, r"^#define\s+MAX_MEM_SIZE\s+(0x[0-9a-fA-F]+)ULL\b", "MAX_MEM_SIZE")

    u_wfirst = _extract_int(ufs, r"^#define\s+UFS_NX_WRITE_FIRST\s+(\d+)ULL\b", "UFS_NX_WRITE_FIRST")
    u_wend = _extract_int(ufs, r"^#define\s+UFS_NX_WRITE_END\s+(\d+)ULL\b", "UFS_NX_WRITE_END")
    u_first = _extract_int(ufs, r"^#define\s+UFS_NX_UNIXNU_FIRST\s+(\d+)ULL\b", "UFS_NX_UNIXNU_FIRST")
    u_blocks = _extract_int(ufs, r"^#define\s+UFS_NX_UNIXNU_BLOCKS\s+(\d+)ULL\b", "UFS_NX_UNIXNU_BLOCKS")
    u_vfirst = _extract_int(ufs, r"^#define\s+UFS_NX_VAR_FIRST\s+(\d+)ULL\b", "UFS_NX_VAR_FIRST")
    u_vend = _extract_int(ufs, r"^#define\s+UFS_NX_VAR_END\s+(\d+)ULL\b", "UFS_NX_VAR_END")

    h_first = _extract_int(ufshc_h, r"^#define\s+UFSHC_NX_UNIXNU_FIRST\s+(\d+)ULL\b", "UFSHC_NX_UNIXNU_FIRST")
    h_vfirst = _extract_int(ufshc_h, r"^#define\s+UFSHC_NX_VAR_REL_FIRST\s+(\d+)ULL\b", "UFSHC_NX_VAR_REL_FIRST")
    h_vend = _extract_int(ufshc_h, r"^#define\s+UFSHC_NX_VAR_REL_END\s+(\d+)ULL\b", "UFSHC_NX_VAR_REL_END")

    c_afirst = _extract_int(ufshc_c, r"^_Static_assert\(UFSHC_NX_VAR_ABS_FIRST\s*==\s*(\d+)ULL,", "ufshc.c ABS_FIRST assert")
    c_aend = _extract_int(ufshc_c, r"^_Static_assert\(UFSHC_NX_VAR_ABS_END\s*==\s*(\d+)ULL,", "ufshc.c ABS_END assert")
    c_blocks = _extract_int(ufshc_c, r"^_Static_assert\(UFSHC_NX_VAR_BLOCKS\s*==\s*(\d+)ULL,", "ufshc.c VAR_BLOCKS assert")
    c_bytes = _extract_int(ufshc_c, r"^_Static_assert\(UFSHC_NX_VAR_BYTES\s*==\s*(\d+)ULL,", "ufshc.c VAR_BYTES assert")

    i_cap = _extract_int(init, r"^#define\s+HFSX_MAX_UFS_VAR_BLOCKS\s+(\d+)u\b", "HFSX_MAX_UFS_VAR_BLOCKS")

    errors: list[str] = []
    if l_wfirst != WRITE_FIRST_BLOCKS or u_wfirst != WRITE_FIRST_BLOCKS or u_vfirst != WRITE_FIRST_BLOCKS or h_vfirst != WRITE_FIRST_BLOCKS:
        errors.append(f"write_first mismatch: loader={l_wfirst} ufs={u_wfirst}/{u_vfirst} ufshc={h_vfirst} want={WRITE_FIRST_BLOCKS}")
    if not (l_first == u_first == h_first):
        errors.append(f"unixnu start_lba mismatch: loader={l_first} ufs={u_first} ufshc={h_first}")
    if not (l_blocks == u_blocks == l_wend == u_wend == u_vend == h_vend):
        errors.append(
            f"unixnu total_blocks/write_end mismatch: loader=({l_blocks},{l_wend}) "
            f"ufs=({u_blocks},{u_wend},{u_vend}) ufshc={h_vend}"
        )
    if l_last != l_first + l_blocks - 1:
        errors.append(f"loader BLOCK_NX_UNIXNU_LAST={l_last} != {l_first + l_blocks - 1}")
    want_afirst = l_first + WRITE_FIRST_BLOCKS
    want_aend = l_first + l_blocks
    want_vblocks = l_blocks - WRITE_FIRST_BLOCKS
    want_vbytes = want_vblocks * BLK
    if not (l_afirst == c_afirst == want_afirst):
        errors.append(f"abs_write_first mismatch: loader={l_afirst} ufshc.c={c_afirst} want={want_afirst}")
    if not (l_aend == c_aend == want_aend):
        errors.append(f"abs_write_end mismatch: loader={l_aend} ufshc.c={c_aend} want={want_aend}")
    if c_blocks != want_vblocks or c_bytes != want_vbytes:
        errors.append(f"ufshc.c var size assert mismatch: blocks={c_blocks} (want {want_vblocks}), bytes={c_bytes} (want {want_vbytes})")
    if i_cap < want_vblocks:
        errors.append(f"init.c HFSX_MAX_UFS_VAR_BLOCKS={i_cap} < var_blocks={want_vblocks} (init will refuse to mount /dev/ufs_var!)")
    if l_first < MIN_START_LBA or want_aend >= MAX_SCSI10_LBA_END:
        errors.append(f"LBA range out of bounds: [{l_first}, {want_aend})")

    if errors:
        raise RuntimeError("Geometry consistency check FAILED:\n  - " + "\n  - ".join(errors))

    return {
        "start_lba": l_first,
        "last_lba": l_last,
        "total_blocks": l_blocks,
        "total_gib": l_blocks / GIB_BLOCKS,
        "var_blocks": want_vblocks,
        "var_gib": want_vblocks / GIB_BLOCKS,
        "abs_write_first": want_afirst,
        "abs_write_end": want_aend,
        "unique_guid": l_guid,
        "hfsx_max_blocks": i_cap,
        "max_mem_size": hex(l_max_mem),
    }


def compute_updates(repo: Path, geo: Geometry) -> dict[Path, str]:
    validate_geometry(geo)
    paths = _target_paths(repo)
    for key, p in paths.items():
        if not p.is_file():
            raise FileNotFoundError(f"Missing required file ({key}): {p}")

    guid_c = uuid_to_efi_guid_c(geo.unique_guid)
    # Verify exact round-trip before editing any file
    if efi_guid_c_to_uuid(guid_c) != normalize_uuid(geo.unique_guid):
        raise AssertionError("EFI GUID round-trip mismatch")

    updates: dict[Path, str] = {}

    loader = paths["loader"].read_text(encoding="utf-8")
    loader = _sub_exactly_one(loader, r"^(#define\s+BLOCK_NX_UNIXNU_FIRST\s+)\d+ULL\b", rf"\g<1>{geo.start_lba}ULL", "BLOCK_NX_UNIXNU_FIRST")
    loader = _sub_exactly_one(loader, r"^(#define\s+BLOCK_NX_UNIXNU_LAST\s+)\d+ULL\b", rf"\g<1>{geo.last_lba}ULL", "BLOCK_NX_UNIXNU_LAST")
    loader = _sub_exactly_one(loader, r"^(#define\s+BLOCK_NX_UNIXNU_BLOCKS\s+)\d+ULL\b", rf"\g<1>{geo.total_blocks}ULL", "BLOCK_NX_UNIXNU_BLOCKS")
    loader = _sub_exactly_one(loader, r"^(#define\s+BLOCK_NX_WRITE_END\s+)\d+ULL\b", rf"\g<1>{geo.total_blocks}ULL", "BLOCK_NX_WRITE_END")
    loader = _sub_exactly_one(
        loader,
        r'^(_Static_assert\(BLOCK_NX_ABS_WRITE_FIRST\s*==\s*)\d+(ULL,\s*"NX789J abs write lower bound must be )\d+("\);)$',
        rf"\g<1>{geo.abs_write_first}\g<2>{geo.abs_write_first}\g<3>",
        "BLOCK_NX_ABS_WRITE_FIRST assert",
    )
    loader = _sub_exactly_one(
        loader,
        r'^(_Static_assert\(BLOCK_NX_ABS_WRITE_END\s*==\s*)\d+(ULL,\s*"NX789J abs write upper bound must be )\d+("\);)$',
        rf"\g<1>{geo.abs_write_end}\g<2>{geo.abs_write_end}\g<3>",
        "BLOCK_NX_ABS_WRITE_END assert",
    )
    loader = _sub_exactly_one(
        loader,
        r"^(#define\s+BLOCK_NX_UNIXNU_UNIQ\s+)\{[^\n]+\}(\s*)$",
        rf"\g<1>{guid_c}\g<2>",
        "BLOCK_NX_UNIXNU_UNIQ",
    )
    if geo.max_mem_hex is not None:
        loader = _sub_exactly_one(
            loader,
            r"^(#define\s+MAX_MEM_SIZE\s+)0x[0-9a-fA-F]+ULL\b",
            rf"\g<1>{geo.max_mem_hex}",
            "MAX_MEM_SIZE",
        )
    updates[paths["loader"]] = loader

    ufs = paths["ufs"].read_text(encoding="utf-8")
    ufs = _sub_exactly_one(ufs, r"^(#define\s+UFS_NX_WRITE_END\s+)\d+ULL\b", rf"\g<1>{geo.total_blocks}ULL", "UFS_NX_WRITE_END")
    ufs = _sub_exactly_one(ufs, r"^(#define\s+UFS_NX_UNIXNU_FIRST\s+)\d+ULL\b", rf"\g<1>{geo.start_lba}ULL", "UFS_NX_UNIXNU_FIRST")
    ufs = _sub_exactly_one(ufs, r"^(#define\s+UFS_NX_UNIXNU_BLOCKS\s+)\d+ULL\b", rf"\g<1>{geo.total_blocks}ULL", "UFS_NX_UNIXNU_BLOCKS")
    ufs = _sub_exactly_one(ufs, r"^(#define\s+UFS_NX_VAR_END\s+)\d+ULL\b", rf"\g<1>{geo.total_blocks}ULL", "UFS_NX_VAR_END")
    updates[paths["ufs"]] = ufs

    ufshc_h = paths["ufshc_h"].read_text(encoding="utf-8")
    ufshc_h = _sub_exactly_one(ufshc_h, r"^(#define\s+UFSHC_NX_UNIXNU_FIRST\s+)\d+ULL\b", rf"\g<1>{geo.start_lba}ULL", "UFSHC_NX_UNIXNU_FIRST")
    ufshc_h = _sub_exactly_one(ufshc_h, r"^(#define\s+UFSHC_NX_VAR_REL_END\s+)\d+ULL\b", rf"\g<1>{geo.total_blocks}ULL", "UFSHC_NX_VAR_REL_END")
    updates[paths["ufshc_h"]] = ufshc_h

    ufshc_c = paths["ufshc_c"].read_text(encoding="utf-8")
    ufshc_c = _sub_exactly_one(
        ufshc_c,
        r"^(_Static_assert\(UFSHC_NX_VAR_ABS_FIRST\s*==\s*)\d+ULL\b",
        rf"\g<1>{geo.abs_write_first}ULL",
        "UFSHC_NX_VAR_ABS_FIRST assert",
    )
    ufshc_c = _sub_exactly_one(
        ufshc_c,
        r"^(_Static_assert\(UFSHC_NX_VAR_ABS_END\s*==\s*)\d+ULL\b",
        rf"\g<1>{geo.abs_write_end}ULL",
        "UFSHC_NX_VAR_ABS_END assert",
    )
    ufshc_c = _sub_exactly_one(
        ufshc_c,
        r"^(_Static_assert\(UFSHC_NX_VAR_BLOCKS\s*==\s*)\d+ULL\b",
        rf"\g<1>{geo.var_blocks}ULL",
        "UFSHC_NX_VAR_BLOCKS assert",
    )
    ufshc_c = _sub_exactly_one(
        ufshc_c,
        r"^(_Static_assert\(UFSHC_NX_VAR_BYTES\s*==\s*)\d+ULL\b",
        rf"\g<1>{geo.var_bytes}ULL",
        "UFSHC_NX_VAR_BYTES assert",
    )
    updates[paths["ufshc_c"]] = ufshc_c

    init = paths["init"].read_text(encoding="utf-8")
    init = _sub_exactly_one(
        init,
        r"^(#define\s+HFSX_MAX_UFS_VAR_BLOCKS\s+)\d+u\b",
        rf"\g<1>{geo.hfsx_max_blocks}u",
        "HFSX_MAX_UFS_VAR_BLOCKS",
    )
    updates[paths["init"]] = init

    return updates


def apply_geometry(repo: Path, geo: Geometry, *, dry_run: bool = False) -> dict[Path, str]:
    updates = compute_updates(repo, geo)
    if dry_run:
        return updates

    # Save originals for rollback if any write fails mid-way
    originals = {p: p.read_bytes() for p in updates}
    written: list[Path] = []
    try:
        for p, text in updates.items():
            tmp = p.with_suffix(p.suffix + ".tmp_geom")
            tmp.write_bytes(text.encode("utf-8"))
            tmp.replace(p)
            written.append(p)
    except Exception:
        for p in written:
            p.write_bytes(originals[p])
        raise
    return updates


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--repo", type=Path, default=DEFAULT_REPO, help="Repository root (default: auto-detected)")
    ap.add_argument("--check", action="store_true", help="Verify all 5 geometry sites are consistent (read-only)")
    ap.add_argument("--start-lba", type=int, help="unixnu start 4K LBA from `sgdisk --info=13 /dev/block/sda`")
    sz_grp = ap.add_mutually_exclusive_group()
    sz_grp.add_argument("--size-gib", type=int, help="unixnu total size in GiB (e.g. 32 or 114)")
    sz_grp.add_argument("--total-blocks", type=int, help="unixnu total 4K block count (e.g. 8388608 or 29884416)")
    ap.add_argument(
        "--unique-guid",
        default=DEFAULT_UNIQUE_GUID,
        help=f"unixnu partition Unique GUID from sgdisk (default: {DEFAULT_UNIQUE_GUID})",
    )
    ap.add_argument(
        "--ram-gib",
        type=int,
        choices=(8, 12),
        default=None,
        help="Optionally update loader.c MAX_MEM_SIZE (8 -> 0x1F0000000, 12 -> 0x340000000)",
    )
    ap.add_argument("--dry-run", action="store_true", help="Validate and compute edits without writing files")
    args = ap.parse_args(argv)

    repo = args.repo.resolve()
    if args.check:
        info = check_repo(repo)
        print(
            "GEOMETRY_CHECK_OK "
            f"start_lba={info['start_lba']} last_lba={info['last_lba']} "
            f"total_blocks={info['total_blocks']} ({info['total_gib']:.2f} GiB) "
            f"var_blocks={info['var_blocks']} ({info['var_gib']:.2f} GiB) "
            f"abs_write=[{info['abs_write_first']}, {info['abs_write_end']}) "
            f"unique_guid={info['unique_guid']} hfsx_cap={info['hfsx_max_blocks']} "
            f"max_mem={info['max_mem_size']}"
        )
        return 0

    if args.start_lba is None or (args.size_gib is None and args.total_blocks is None):
        ap.error("Provide --start-lba and one of --size-gib / --total-blocks (or pass --check)")

    total_blocks = args.total_blocks if args.total_blocks is not None else args.size_gib * GIB_BLOCKS
    geo = Geometry(
        start_lba=args.start_lba,
        total_blocks=total_blocks,
        unique_guid=normalize_uuid(args.unique_guid),
        ram_gib=args.ram_gib,
    )
    updates = apply_geometry(repo, geo, dry_run=args.dry_run)
    mode = "DRY_RUN_OK" if args.dry_run else "GEOMETRY_CONFIGURED_OK"
    print(
        f"{mode} files={len(updates)} start_lba={geo.start_lba} last_lba={geo.last_lba} "
        f"total_blocks={geo.total_blocks} ({geo.total_blocks / GIB_BLOCKS:.2f} GiB) "
        f"abs_write=[{geo.abs_write_first}, {geo.abs_write_end}) "
        f"var_blocks={geo.var_blocks} ({geo.var_blocks / GIB_BLOCKS:.2f} GiB) "
        f"hfsx_cap={geo.hfsx_max_blocks} unique_guid={geo.unique_guid}"
    )
    if geo.ram_gib == 12:
        print(
            "NOTE: --ram-gib 12 updated loader.c MAX_MEM_SIZE=0x340000000ULL. "
            "You MUST also set BOOTSTRAP_TABLE_SIZE = ARM_PGBYTES * 36 in XNU osfmk/arm64/pmap.h before rebuilding XNU!"
        )
    if not args.dry_run:
        info = check_repo(repo)
        print(f"POST_WRITE_CHECK_OK total_gib={info['total_gib']:.2f} var_gib={info['var_gib']:.2f}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
