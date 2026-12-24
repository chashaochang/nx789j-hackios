"""Exercise a separate 114 GiB init candidate. No image export, execution or installation."""
import argparse
import json
from pathlib import Path
import re
import subprocess
import tempfile

import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts/release"))
import audit_114g as audit

HERE = Path(__file__).resolve().parent


def geometry(tree):
    for file, groups in (
        ("loader/loader.c", {
            31506176: ["BLOCK_NX_UNIXNU_FIRST"], 61390591: ["BLOCK_NX_UNIXNU_LAST"],
            29884416: ["BLOCK_NX_UNIXNU_BLOCKS", "BLOCK_NX_WRITE_END"],
            3670016: ["BLOCK_NX_WRITE_FIRST"], 0x340000000: ["MAX_MEM_SIZE"]}),
        (audit.DEV + "redwood_ufs.c", {
            31506176: ["UFS_NX_UNIXNU_FIRST"], 160: ["BLOCK_MAX_PARTS"],
            29884416: ["UFS_NX_UNIXNU_BLOCKS", "UFS_NX_WRITE_END", "UFS_NX_VAR_END"],
            3670016: ["UFS_NX_WRITE_FIRST", "UFS_NX_VAR_FIRST"]}),
        (audit.DEV + "redwood_ufshc.h", {
            31506176: ["UFSHC_NX_UNIXNU_FIRST"], 3670016: ["UFSHC_NX_VAR_REL_FIRST"],
            29884416: ["UFSHC_NX_VAR_REL_END"]}),
    ):
        text = tree[file].decode()
        for value, names in groups.items():
            for name in names:
                matches = re.findall(r"^#define\s+" + name + r"\s+(0x[\da-fA-F]+|\d+)(?:ULL)?\b", text, re.M)
                if len(matches) != 1 or int(matches[0], 0) != value:
                    raise ValueError(f"unexpected {file} {name}")
    print("Historical loader/UFS/UFSHC: data LBAs [35176192, 61390592), 26214400 x 4096 B")


def check_pmap(path):
    # Accept only the saved v76 input after the main XNU patch, or its exact W1 result.
    before = "ea589cc0957547b1dc7aed470afb8b3a6d313d7fc803ec84ddad136cb707ea19"
    after = "90c4debe6fa709b3f46ae86c0da719172d525c8092bed084fcf2613d5a8b9ef0"
    data = path.read_bytes()
    if audit.sha(data) == before:
        data = data.replace(b"BOOTSTRAP_TABLE_SIZE (ARM_PGBYTES * 20)",
                            b"BOOTSTRAP_TABLE_SIZE (ARM_PGBYTES * 36)", 1)
    audit.checked(data, after, "W1 pmap.h")
    # 4 KiB pages, two bootstrap mappings. Allow one extra 1 GiB region per mapping.
    pages = 2 * (1 + 13 + 1)
    print(f"W1 pmap.h matched. 13 GiB worst-case estimate: {pages}/36 pages (4 KiB model).")


def candidate_source(historical):
    text = historical.decode()
    left = text.index("static int\nprobe_ufs_var_hfs_header(")
    keep = text.index("static int\nmount_ufs_var_hfs(", left)
    start = text.index("static int\nvar_fs_hfs_try_mount(", keep)
    end = text.index("/*\n * Standby replacement", start)
    guard = (HERE / "hfs_guard_114g.c").read_text()
    text = text[:left] + text[keep:start] + guard + "\n" + text[end:]
    text = re.sub(r"^#define HFSX_MAX_UFS_VAR_BLOCKS .*$",
                  "#define HFSX_MAX_UFS_VAR_BLOCKS 26214400u", text, flags=re.M)
    text = text.replace("5.5 GiB / 4 KiB", "100 GiB / 4 KiB")
    # Never fall through to the old ramfs + var_store migration on this dedicated profile.
    call = "var_hfs_active = var_fs_hfs_try_mount(&hfs_fresh);"
    if text.count(call) != 1 or "newfs_hfs" in text or "fsck_hfs" in text:
        raise ValueError("unexpected init mount path")
    text = text.replace(call, call + r'''
	if (!var_hfs_active) {
		printf("114G: data volume refused or mount failed. Recovery required.\n");
		/* Darwin sigsuspend(0): hold PID 1 without polling or starting var_store. */
		for (;;) {
			(void)mini_syscall(111, 0, 0, 0, 0, 0, 0);
		}
	}''')
    return text.encode()


def simulate_guard(src, compiler):
    text = src.decode()
    header = text[text.index("/* HFS_INIT_LOGIC_START */"):text.index("static int\nis_var_store_argv0")]
    guard = text[text.index("/* Offline 114 GiB init candidate."):text.index("/*\n * Standby replacement")]
    start = text.index("var_hfs_active = var_fs_hfs_try_mount(&hfs_fresh);")
    gate = text[start:text.index("if (var_hfs_active) {", start)]
    mock = (HERE / "hfs_guard_mock.c").read_text()
    code = mock.replace("/* HEADER */", header).replace("/* GUARD */", guard).replace("/* GATE */", gate)
    with tempfile.TemporaryDirectory(prefix="guard114-") as tmp:
        subprocess.run([compiler, "-std=c11", "-O1", "-Wall", "-Wextra", "-Werror",
                        "-fsanitize=address,undefined", "-fno-sanitize-recover=all",
                        "-x", "c", "-", "-o", "guard"], cwd=tmp, input=code, text=True, check=True)
        subprocess.run([Path(tmp) / "guard"], cwd=tmp, check=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--source-root", type=Path, default=audit.ROOT)
    parser.add_argument("--pmap", type=Path, help="optional W1 pmap.h or pre-W1 backup")
    parser.add_argument("--cc", default="clang")
    parser.add_argument("--reference", type=Path)
    parser.add_argument("--libmini", type=Path)
    for tool in ("clang", "ld", "otool", "ldid"):
        parser.add_argument("--" + tool, default=tool)
    args = parser.parse_args()
    if bool(args.reference) != bool(args.libmini):
        parser.error("provide --reference and --libmini together")
    profile = json.loads(audit.PROFILE.read_text())
    _, tree = audit.sources(profile, args.source_root)
    geometry(tree)
    if args.pmap:
        check_pmap(args.pmap)
    candidate = candidate_source(tree["userland/init.c"])
    print("candidate source SHA-256:", audit.sha(candidate), flush=True)
    simulate_guard(candidate, args.cc)
    if args.reference:
        audit.compare_init(profile, tree["userland/init.c"], args)
        audit.compare_init(profile, candidate, args, candidate=True)
    print("OFFLINE ONLY: no boot, no actual mount, historical release remains BLOCKED.")


if __name__ == "__main__":
    main()
