#!/usr/bin/env python3
"""Pre-GitHub-publish compliance and privacy scanner for NX789J HakIOS repositories.

Checks either git-tracked files (`--git-tracked-only`) or an entire directory tree for:
  1. Forbidden copyrighted / proprietary / credential blobs:
     *.ipsw, *.apfs, *.dmg, hkfont01.bin, cam3a.tar, *.mbn, *.elf, *.cred,
     *.p12, *.mobileprovision, id_rsa, id_ed25519, *.pem
  2. Oversized binaries (> --max-file-mb, default 50 MiB).
  3. Optional personal identifiers (--strict-personal): private RFC1918 IPs, emails,
     NX789J serial patterns and optional local markers from NX789J_PRIVATE_MARKERS (one per line).
"""
from __future__ import annotations

import argparse
import json
import os
import re
import subprocess
import sys
from pathlib import Path
from typing import Dict, List

FORBIDDEN_EXTS = {
    ".ipsw", ".apfs", ".dmg", ".mbn", ".elf", ".cred",
    ".img", ".efi", ".so", ".dylib", ".bin", ".zip", ".ipa", ".tar", ".7z", ".tgz",
    ".p12", ".mobileprovision", ".key", ".pem", ".sidb",
}

FORBIDDEN_NAMES = {
    "hkfont01.bin",
    "cam3a.tar",
    "id_rsa",
    "id_ed25519",
    "enrollment.snapshot",
}

SKIP_DIRS = {".git"}

PRIVATE_IP_RE = re.compile(r"\b(?:192\.168|10\.\d{1,3}|172\.(?:1[6-9]|2\d|3[01]))\.\d{1,3}\.\d{1,3}\b")
EMAIL_RE = re.compile(r"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}")
PRIVATE_KEY_HEADER_RE = re.compile(r"-----BEGIN (?:[A-Z0-9]+ )*PRIVATE KEY-----")
SERIAL_RE = re.compile(r"(?<![a-z0-9])FY[0-9]{7}[A-Z0-9]{3}(?![a-z0-9])", re.I)
LOCAL_PATH_RE = re.compile(r"/storage/Users/[\w.-]+/")
JOINED_LITERAL_RE = re.compile(r"""['"]\s*\+\s*['"]""")


def fail_walk(error: OSError) -> None:
    raise error


def collect_paths(root: Path, git_tracked_only: bool) -> List[Path]:
    if git_tracked_only:
        out = subprocess.check_output(["git", "-C", str(root), "ls-files", "-z"], text=False)
        return [root / os.fsdecode(p) for p in out.split(b"\x00") if p]
    found: List[Path] = []
    for cur, dirs, files in os.walk(root, onerror=fail_walk):
        dirs[:] = [d for d in sorted(dirs) if d not in SKIP_DIRS]
        cur_p = Path(cur)
        found.extend(cur_p / d for d in dirs if (cur_p / d).is_symlink())
        for fn in sorted(files):
            found.append(cur_p / fn)
    return found


def main() -> int:
    ap = argparse.ArgumentParser(description="Audit repository safety before publishing to GitHub")
    ap.add_argument("--root", default=".", help="Repository root directory")
    ap.add_argument("--git-tracked-only", action="store_true", help="Scan only git-tracked files")
    ap.add_argument("--strict-personal", action="store_true", help="Flag private IPs and emails in text files")
    ap.add_argument("--max-file-mb", type=float, default=50.0, help="Flag files exceeding this size in MiB")
    ap.add_argument("--json", action="store_true", help="Emit JSON report")
    args = ap.parse_args()

    root = Path(args.root).resolve()
    if not root.is_dir():
        ap.error("root must be an existing directory")
    markers = os.environ.get("NX789J_PRIVATE_MARKERS", "").splitlines()
    max_bytes = int(args.max_file_mb * 1024 * 1024)
    paths = collect_paths(root, args.git_tracked_only)

    violations: List[Dict[str, str]] = []
    warnings: List[Dict[str, str]] = []

    for p in paths:
        rel = str(p.relative_to(root))
        if p.is_symlink() or not p.is_file() or not p.resolve().is_relative_to(root):
            violations.append({"kind": "invalid_path", "path": rel, "detail": "missing, linked or non-regular input"})
            continue
        name_l = p.name.lower()
        suf_l = p.suffix.lower()

        if name_l in FORBIDDEN_NAMES or suf_l in FORBIDDEN_EXTS:
            violations.append({"kind": "forbidden_blob", "path": rel, "detail": f"name/ext blocked ({p.name})"})
            continue

        sz = p.stat().st_size
        if sz > max_bytes:
            violations.append({"kind": "oversized_file", "path": rel, "detail": f"{sz / (1024 * 1024):.2f} MiB > {args.max_file_mb} MiB"})
            continue

        data = p.read_bytes()
        if b"\x00" in data:
            warnings.append({"kind": "binary_review", "path": rel, "detail": "inspect binary and metadata separately"})
        txt = data.decode("utf-8", errors="replace")
        if PRIVATE_KEY_HEADER_RE.search(txt):
            violations.append({"kind": "private_key", "path": rel, "detail": "PEM/OpenSSH private key header found"})
        if args.strict_personal:
            joined = JOINED_LITERAL_RE.sub("", txt) if "+" in txt else txt
            if SERIAL_RE.search(joined) or SERIAL_RE.search(rel):
                violations.append({"kind": "personal_serial", "path": rel, "detail": "possible device serial"})
            if any(m and (m in txt or m in joined or m in rel) for m in markers):
                violations.append({"kind": "private_marker", "path": rel, "detail": "local marker matched"})
            if LOCAL_PATH_RE.search(txt):
                warnings.append({"kind": "local_path", "path": rel, "detail": "host-specific user path"})
            ips = sorted(set(PRIVATE_IP_RE.findall(txt)))
            if ips:
                warnings.append({"kind": "private_ip", "path": rel, "detail": f"{len(ips)} candidate(s)"})
            emails = {e for e in EMAIL_RE.findall(txt) if not re.search(r"@[123]x\.png$", e)}
            if emails:
                warnings.append({"kind": "email", "path": rel, "detail": f"{len(emails)} candidate(s)"})
    report = {
        "root": str(root),
        "git_tracked_only": args.git_tracked_only,
        "files_scanned": len(paths),
        "violations_count": len(violations),
        "warnings_count": len(warnings),
        "violations": violations,
        "warnings": warnings,
    }
    if args.json:
        print(json.dumps(report, indent=2))
    else:
        print(f"OPENSOURCE_AUDIT scanned={len(paths)} violations={len(violations)} warnings={len(warnings)}")
        for v in violations[:40]:
            print(f"  [FAIL] {v['kind']}: {v['path']} ({v['detail']})")
        if len(violations) > 40:
            print(f"  ... ({len(violations) - 40} more violations)")
        for w in warnings[:20]:
            print(f"  [WARN] {w['kind']}: {w['path']} ({w['detail']})")
    return 1 if violations else 0


if __name__ == "__main__":
    sys.exit(main())
