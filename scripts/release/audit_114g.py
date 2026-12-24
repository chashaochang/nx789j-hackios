#!/usr/bin/env python3
"""Offline only. Check historical storage inputs and exercise the init decision with simulated I/O."""
import argparse
import hashlib
import json
from pathlib import Path
import struct
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
PROFILE = Path(__file__).with_name("114g-reference.json")
DEV = "patches/xnu-12377/added/bsd/dev/"
CASES = {"blank", "18GiB", "100GiB", "101GiB", "bad_journal", "other_signature", "io_error"}


def sha(data):
    return hashlib.sha256(data).hexdigest()


def checked(data, expected, label):
    if sha(data) != expected:
        raise ValueError(f"{label}: SHA-256 mismatch")
    return data


def replay(data, record):
    lines = checked(data, record["base"], "original input").decode().split("\n")
    for change in record["changes"]:
        index = change["line"] - 1
        if not 0 <= index < len(lines) or lines[index] != change["before"]:
            raise ValueError(f"unexpected input at line {index + 1}")
        lines[index] = change["after"]
    return checked("\n".join(lines).encode(), record["reference"], "replayed input")


def sources(profile, root):
    names = {"loader/loader.c", DEV+"redwood_ufs.c", DEV+"redwood_ufshc.c",
             DEV+"redwood_ufshc.h", "userland/init.c"}
    if set(profile["files"]) != names:
        raise ValueError("unexpected source inventory")
    root = root.resolve(strict=True)
    originals = {}
    for name in sorted(names):
        source = root / name
        if source.is_symlink() or not source.is_file() or not source.resolve().is_relative_to(root):
            raise ValueError(f"expected a regular source under --source-root: {name}")
        originals[name] = source.read_bytes()
    result = {name: replay(data, profile["files"][name]) for name, data in originals.items()}
    return originals["userland/init.c"], result


def uuid_offset(image):
    # Compare load commands, never rewrite a Mach-O or alter its UUID.
    magic, cpu, _, kind, count, size, _, _ = struct.unpack_from("<8I", image)
    if (magic, cpu, kind) != (0xfeedfacf, 0x100000c, 2) or 32 + size > len(image):
        raise ValueError("expected a 64-bit arm64 Mach-O executable")
    pos = 32
    uuid = None
    for _ in range(count):
        cmd, n = struct.unpack_from("<II", image, pos)
        if n < 8 or n % 8 or pos + n > 32 + size:
            raise ValueError("invalid load command")
        if cmd == 0x1b:
            if uuid is not None or n != 24:
                raise ValueError("invalid LC_UUID")
            uuid = pos + 8
        pos += n
    if uuid is None or pos != 32 + size:
        raise ValueError("missing LC_UUID or invalid command table")
    return uuid


def compare_images(original, built):
    offset = uuid_offset(original)
    if (uuid_offset(built) != offset or original[:offset] != built[:offset]
            or original[offset+16:] != built[offset+16:]):
        raise ValueError("historical init differs outside LC_UUID")
    return "identical" if original == built else f"only LC_UUID differs at {offset}..{offset+15}"


def compare_init(profile, src, args, *, candidate=False):
    # All inputs are copied into a private directory. The linked init is never run or exported.
    ref = checked(args.reference.read_bytes(), profile["historical_init_sha256"], "historical init")
    with tempfile.TemporaryDirectory(prefix="init-audit-") as tmp:
        work = Path(tmp)
        for name in ("mini.c", "mini.h", "start.S"):
            data = checked((args.libmini/name).read_bytes(), profile["libmini"][name], name)
            (work/name).write_bytes(data)
        (work/"init.c").write_bytes(src)
        for name in ("mini.c", "start.S", "init.c"):
            subprocess.run([args.clang, "-target", "arm64e-apple-ios17.0", "-Os", "-static",
                            "-nostdlib", "-ffreestanding", "-fno-stack-protector", "-fno-builtin",
                            "-Wall", "-Wextra", "-Werror", "-Wno-unused-function",
                            "-Wno-unused-parameter", "-I.", "-c", name], cwd=work, check=True)
        subprocess.run([args.ld, "-Z", "-arch", "arm64e", "-platform_version", "ios", "17.0",
                        "17.0", "-static", "-e", "_start", "-pagezero_size", "0x100000000",
                        "init.o", "mini.o", "start.o", "-o", "init_114g"], cwd=work, check=True)
        binary = work/"init_114g"
        built = binary.read_bytes()
        if candidate:
            if b"newfs_hfs" in built or b"fsck_hfs" in built or b"114G: data volume refused" not in built:
                raise ValueError("candidate binary failed recovery-path checks")
            comparison = "guard candidate, not a historical match"
        else:
            comparison = compare_images(ref, built)
        subprocess.run([args.ldid, "-S", str(binary)], check=True)
        if binary.read_bytes() == built:
            raise ValueError("ldid left the rebuilt binary unchanged")
        deps = subprocess.check_output([args.otool, "-L", str(binary)], text=True)
        if "PrivateFrameworks" in deps or not deps.strip():
            raise ValueError("dependency check failed")
        print(f"init pre-sign {sha(built)} ({len(built)} B): {comparison}")
        print(f"signed local test only: {sha(binary.read_bytes())}, no PrivateFrameworks")


def simulate(src, label, cc):
    text = src.decode()
    header = text[text.index("/* HFS_INIT_LOGIC_START */"):text.index("static int\nis_var_store_argv0")]
    start = text.index("static int\nvar_fs_hfs_try_mount(")
    decision = text[start:text.index("\n}", start)+2]
    harness = Path(__file__).with_name("hfs_probe_mock.c").read_text()
    harness = harness.replace("/* HEADER */", header).replace("/* DECISION */", decision)
    with tempfile.TemporaryDirectory(prefix="hfs-probe-") as tmp:
        path = Path(tmp)
        (path/"probe.c").write_text(harness)
        subprocess.run([cc, "-std=c11", "-Wall", "-Wextra", "-Werror", "-O1",
                        "-fsanitize=address,undefined", "-fno-sanitize-recover=all",
                        "probe.c", "-o", "probe"], cwd=path, check=True)
        output = subprocess.check_output([str(path/"probe")], cwd=path, text=True)
    rows = parse_observations(output)
    print(label, rows)
    return rows


def parse_observations(output):
    lines = output.splitlines()
    rows = dict(line.split() for line in lines)
    if len(lines) != len(CASES) or set(rows) != CASES:
        raise ValueError("missing, duplicate or unknown probe case")
    if set(rows.values()) - {"mount", "stop", "format_requested"}:
        raise ValueError("unexpected probe action")
    return rows


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--source-root", type=Path, default=ROOT, help="local v76 source directory")
    p.add_argument("--cc", default="clang")
    p.add_argument("--reference", type=Path, help="optional archived init for a temporary offline build")
    p.add_argument("--libmini", type=Path)
    p.add_argument("--clang", default="clang")
    p.add_argument("--ld", default="ld")
    p.add_argument("--otool", default="otool")
    p.add_argument("--ldid", default="ldid")
    args = p.parse_args()
    if bool(args.reference) != bool(args.libmini):
        p.error("provide --reference and --libmini together")
    profile = json.loads(PROFILE.read_text())
    original, restored = sources(profile, args.source_root)
    custom = restored["userland/init.c"]
    print(f"Matched {len(restored)} pinned historical source inputs")
    if args.reference:
        compare_init(profile, custom, args)
    upstream = simulate(original, "upstream 32 GiB", args.cc)
    custom_result = simulate(custom, "historical 114 GiB", args.cc)
    if upstream["18GiB"] != "mount" or custom_result["100GiB"] != "mount":
        raise ValueError("valid control volume was not accepted")
    for result in (upstream, custom_result):
        if result["io_error"] != "stop":
            raise ValueError("I/O error was not handled safely")
    blocked = False
    if "format_requested" in (*upstream.values(), *custom_result.values()):
        print("BLOCKED: a rejected header can request formatting.")
        blocked = True
    if custom_result["101GiB"] == "mount":
        print("BLOCKED: a 101 GiB header passes the check for a 100 GiB data partition.")
        blocked = True
    print("No device or formatter was used.")
    if blocked:
        return 1
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except (OSError, ValueError, KeyError, TypeError, struct.error, subprocess.CalledProcessError) as exc:
        print(f"Audit incomplete: {exc}", file=sys.stderr)
        raise SystemExit(2)
