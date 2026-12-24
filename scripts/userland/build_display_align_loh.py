#!/usr/bin/env python3
"""
Build NX789J iOS 26.6.2 Display Align tweak & MobileGestalt cache patcher inside `loh`:
  1. RedwoodDisplayAlign.dylib (arm64e MH_DYLIB, 0 PrivateFrameworks)
  2. RedwoodDisplayAlign.plist (TweakInject filter: com.apple.springboard)
  3. rw-patch-mg-screenclass (arm64 MH_EXECUTE, 0 PrivateFrameworks)
  4. display_align_deploy.tar + manifest.json

Usage (inside loh):
  python3 scripts/userland/build_display_align_loh.py [--out ./out/display-align-build]
"""
from __future__ import annotations

import argparse
import hashlib
import io
import json
import os
import plistlib
import re
import shutil
import struct
import subprocess
import sys
import tarfile
from pathlib import Path
import tempfile
_scratch = tempfile.TemporaryDirectory(prefix='nx789j-build-')

REPO = Path(__file__).resolve().parents[2]
SRC_DA = REPO / "userland/display_align"
WORK_ROOT = Path(os.environ.get("NX789J_WORK", REPO / "plugins"))
MG_DIR = WORK_ROOT / "mg-screenclass-fix"
DEFAULT_OUT = REPO / "out/display-align-build"

SDK = Path(os.environ.get("NX789J_SDK", "/opt/unixnu-linux/sdk/iPhoneOS.xnu.sdk"))
CLANG = "/opt/unixnu-linux/llvm/bin/clang"
CLT = Path("/opt/unixnu-linux/CommandLineTools/usr/bin")
LD = str(CLT / "ld")
NM = str(CLT / "nm")
OTOOL = str(CLT / "otool")
LDID = os.environ.get("NX789J_LDID", shutil.which("ldid") or "/usr/local/bin/ldid")

FIXED_MTIME = 1765000000


def run(cmd: list[str], capture: bool = False) -> str:
    if capture:
        r = subprocess.run(cmd, check=True, capture_output=True, text=True)
        return r.stdout
    print("+", " ".join(str(c) for c in cmd), flush=True)
    subprocess.run(cmd, check=True)
    return ""


def sha256_file(p: Path) -> str:
    return hashlib.sha256(p.read_bytes()).hexdigest()


def verify_macho_has_codesig(p: Path) -> None:
    b = p.read_bytes()
    magic, _, _, _, ncmds, _, _ = struct.unpack_from("<IIIIIII", b, 0)
    assert magic == 0xFEEDFACF, f"{p}: not 64-bit Mach-O"
    off = 32
    found = False
    for _ in range(ncmds):
        cmd, cmdsize = struct.unpack_from("<II", b, off)
        if cmd == 0x1D:
            doff, dsz = struct.unpack_from("<II", b, off + 8)
            cs_magic = struct.unpack_from(">I", b, doff)[0]
            assert cs_magic == 0xFADE0CC0 and dsz > 128, f"{p}: bad CS magic {hex(cs_magic)} sz={dsz}"
            found = True
            break
        off += cmdsize
    assert found, f"{p}: missing LC_CODE_SIGNATURE!"
    print(f"  verified LC_CODE_SIGNATURE 0xFADE0CC0 OK: {p.name} ({len(b)} B)")


def parse_tbd_exports(tbd_path: Path) -> set[str]:
    text = tbd_path.read_text(errors="replace")
    syms: set[str] = set()
    sections = re.finditer(
        r"^\s*(symbols|objc-classes|objc-eh-types|objc-ivars)\s*:\s*\[([^\]]*)\]",
        text,
        re.MULTILINE | re.DOTALL,
    )
    for m in sections:
        kind = m.group(1)
        body = m.group(2)
        for tok in re.findall(r"'([^']+)'|\"([^\"]+)\"|([^\s,\[\]]+)", body):
            s = tok[0] or tok[1] or tok[2]
            if not s:
                continue
            if kind == "objc-classes":
                cls = s[1:] if s.startswith("_") else s
                syms.add(f"_OBJC_CLASS_$_{cls}")
                syms.add(f"_OBJC_METACLASS_$_{cls}")
            elif kind == "objc-eh-types":
                cls = s[1:] if s.startswith("_") else s
                syms.add(f"_OBJC_EHTYPE_$_{cls}")
            elif kind == "objc-ivars":
                syms.add(f"_OBJC_IVAR_$_{s}")
            else:
                syms.add(s)
    return syms


def is_data_symbol(sym: str) -> bool:
    prefixes = (
        "_kCF", "_kCM", "_kCV", "_kIO", "_kVT", "_kMTL", "_kCG", "_kCA", "_NS", "_UI",
        "_OBJC_CLASS_$_", "_OBJC_METACLASS_$_", "_OBJC_IVAR_$_", "_OBJC_EHTYPE_$_",
        "___CFConstantStringClassReference", "___stack_chk_guard",
        "__NSConcrete", "_mach_task_self_", "___stderrp", "___stdoutp", "___stdinp",
        "__dispatch_main_q", "_environ",
    )
    return sym.startswith(prefixes)


def build_stub_dylib(
    stub_dir: Path,
    tag: str,
    name: str,
    install_name: str,
    syms: list[str],
    out_path: Path,
    dep_sys: Path | None,
    is_libsystem: bool = False,
) -> None:
    out_path.parent.mkdir(parents=True, exist_ok=True)
    text_syms = sorted(s for s in syms if not is_data_symbol(s))
    data_syms = sorted(s for s in syms if is_data_symbol(s))
    lines: list[str] = []
    if text_syms:
        lines += [".text", ".p2align 2"]
        for s in text_syms:
            lines += [f'.globl "{s}"', f'"{s}":', "    ret"]
    if data_syms:
        lines += [".data", ".p2align 3"]
        for s in data_syms:
            lines += [f'.globl "{s}"', f'"{s}":', "    .quad 0"]
    if not lines:
        lines = [".text", f'.globl "_stub_anchor_{tag}_{name}"', f'"_stub_anchor_{tag}_{name}":', "    ret"]

    s_file = stub_dir / f"{tag}_{name}.s"
    o_file = stub_dir / f"{tag}_{name}.o"
    s_file.write_text("\n".join(lines) + "\n")
    run([CLANG, "-target", "arm64e-apple-ios17.0", "-c", str(s_file), "-o", str(o_file)])

    if is_libsystem:
        kern = stub_dir / tag / "usr/lib/system/libsystem_kernel.dylib"
        kern.parent.mkdir(parents=True, exist_ok=True)
        run([
            LD, "-dylib", "-arch", "arm64e", "-platform_version", "ios", "17.0", "17.0",
            "-umbrella", "System",
            "-install_name", "/usr/lib/system/libsystem_kernel.dylib",
            str(o_file), "-o", str(kern),
        ])
        anc_s = stub_dir / f"{tag}_anchor.s"
        anc_o = stub_dir / f"{tag}_anchor.o"
        anc_s.write_text(".text\n.globl _libsystem_anchor\n_libsystem_anchor:\n    ret\n")
        run([CLANG, "-target", "arm64e-apple-ios17.0", "-c", str(anc_s), "-o", str(anc_o)])
        run([
            LD, "-dylib", "-arch", "arm64e", "-platform_version", "ios", "17.0", "17.0",
            "-syslibroot", str(stub_dir / tag),
            "-install_name", "/usr/lib/libSystem.B.dylib",
            "-reexport_library", str(kern),
            str(anc_o), "-o", str(out_path),
        ])
    else:
        cmd = [
            LD, "-dylib", "-arch", "arm64e", "-platform_version", "ios", "17.0", "17.0",
            "-syslibroot", str(stub_dir / tag),
            "-install_name", install_name,
            str(o_file),
        ]
        if dep_sys is not None:
            cmd.append(str(dep_sys))
        cmd += ["-o", str(out_path)]
        run(cmd)


def link_arm64e_with_stubs(
    stub_dir: Path,
    tag: str,
    obj_paths: list[Path],
    out_path: Path,
    ld_mode: str,
    install_name: str | None,
    lib_specs,
) -> None:
    defined: set[str] = set()
    undef: set[str] = set()
    for obj in obj_paths:
        out = run([NM, "-g", str(obj)], capture=True)
        for line in out.splitlines():
            parts = line.strip().split()
            if len(parts) == 2 and parts[0] == "U":
                undef.add(parts[1])
            elif len(parts) >= 3 and parts[1] != "U":
                defined.add(parts[2])
    external = sorted(undef - defined)

    tbd_maps: dict[str, set[str]] = {}
    for name, _, tbds, manual in lib_specs:
        s = set(manual)
        for t in tbds:
            if t.exists():
                s |= parse_tbd_exports(t)
        if name == "libSystem":
            sys_dir = SDK / "usr/lib/system"
            if sys_dir.is_dir():
                for st in sys_dir.glob("*.tbd"):
                    s |= parse_tbd_exports(st)
        tbd_maps[name] = s

    assigned: dict[str, list[str]] = {name: [] for name, _, _, _ in lib_specs}
    unmatched: list[str] = []
    for sym in external:
        placed = False
        for name, _, _, _ in lib_specs:
            if sym in tbd_maps[name]:
                assigned[name].append(sym)
                placed = True
                break
        if not placed:
            unmatched.append(sym)

    if unmatched:
        for s in list(unmatched):
            if s.startswith(("_objc_", "_OBJC_", "___objc_")):
                assigned["libobjc"].append(s)
                unmatched.remove(s)
            elif s.startswith(("___", "__", "_dispatch_", "_notify_", "_posix_", "_sysctl", "_waitpid", "_mem", "_str")):
                assigned["libSystem"].append(s)
                unmatched.remove(s)
        if unmatched:
            sys.exit(f"[{tag}] UNMATCHED SYMBOLS: {unmatched}")

    if "dyld_stub_binder" not in assigned["libSystem"]:
        assigned["libSystem"].append("dyld_stub_binder")

    print(f"[{tag}] resolved {len(external)} syms:")
    for name, inst, _, _ in lib_specs:
        if assigned[name]:
            print(f"  {name:20s} ({inst}): {len(assigned[name])} syms")

    sys_path = stub_dir / tag / "usr/lib/libSystem.B.dylib"
    build_stub_dylib(stub_dir, tag, "libSystem", "/usr/lib/libSystem.B.dylib", assigned["libSystem"], sys_path, None, is_libsystem=True)

    link_libs = []
    for name, inst, _, _ in lib_specs:
        if name == "libSystem" or not assigned[name]:
            continue
        p = stub_dir / tag / f"{name}.dylib"
        build_stub_dylib(stub_dir, tag, name, inst, assigned[name], p, sys_path)
        link_libs.append(p)
    link_libs.append(sys_path)

    cmd = [LD, ld_mode, "-arch", "arm64e", "-platform_version", "ios", "17.0", "17.0", "-syslibroot", str(stub_dir / tag)]
    if install_name:
        cmd += ["-install_name", install_name]
    cmd += [str(o) for o in obj_paths] + [str(l) for l in link_libs] + ["-o", str(out_path)]
    run(cmd)


def audit_built_artifacts(
    out_dir: Path,
    dylib_out: Path,
    mg_out: Path,
    tar_path: Path,
) -> None:
    filter_data = plistlib.loads((out_dir / "RedwoodDisplayAlign.plist").read_bytes())
    assert filter_data == {"Filter": {"Bundles": ["com.apple.springboard"]}}, f"Bad filter plist: {filter_data}"

    expected_tar_modes = {
        "usr/lib/TweakInject/RedwoodDisplayAlign.dylib": 0o755,
        "usr/lib/TweakInject/RedwoodDisplayAlign.plist": 0o644,
        "usr/bin/rw-patch-mg-screenclass": 0o755,
    }
    with tarfile.open(tar_path, "r") as tf:
        seen = {m.name: m.mode & 0o777 for m in tf.getmembers()}
        assert seen == expected_tar_modes, f"Tar members/modes mismatch: {seen}"
    assert dylib_out.is_file() and mg_out.is_file()
    print("  verified plist filter & display_align_deploy.tar layout PASS")


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", default=str(DEFAULT_OUT), help="Output directory for build artifacts")
    args = ap.parse_args()

    out_dir = Path(args.out)
    tmp_dir = Path(_scratch.name) / "work"
    stub_dir = tmp_dir / "stubs"
    tmp_dir.mkdir(parents=True)
    stub_dir.mkdir(parents=True)
    out_dir.mkdir(parents=True, exist_ok=True)
    assert Path(LDID).is_file(), f"Missing ldid: {LDID}"

    # 1. RedwoodDisplayAlign.dylib (arm64e MH_DYLIB, ZERO PrivateFrameworks)
    da_obj = tmp_dir / "RedwoodDisplayAlign.o"
    run([
        CLANG, "-target", "arm64e-apple-ios17.0", "-isysroot", str(SDK),
        "-Os", "-fPIC", "-fobjc-arc", "-fblocks",
        "-Wall", "-Wextra", "-Werror",
        "-D__API_AVAILABLE_PLATFORM_bridgeos(x)=ios,introduced=1.0",
        f"-I{SRC_DA}",
        f"-I{REPO / 'userland/redmagic_control'}",
        "-c", str(SRC_DA / "RedwoodDisplayAlign.m"), "-o", str(da_obj),
    ])

    dylib_out = out_dir / "RedwoodDisplayAlign.dylib"
    link_arm64e_with_stubs(
        stub_dir, "display_align", [da_obj], dylib_out, "-dylib",
        "/var/jb/usr/lib/TweakInject/RedwoodDisplayAlign.dylib",
        [
            ("UIKit", "/System/Library/Frameworks/UIKit.framework/UIKit",
             [SDK / "System/Library/Frameworks/UIKit.framework/UIKit.tbd"], []),
            ("QuartzCore", "/System/Library/Frameworks/QuartzCore.framework/QuartzCore",
             [SDK / "System/Library/Frameworks/QuartzCore.framework/QuartzCore.tbd"], []),
            ("Foundation", "/System/Library/Frameworks/Foundation.framework/Foundation",
             [SDK / "System/Library/Frameworks/Foundation.framework/Foundation.tbd"], []),
            ("CoreFoundation", "/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation",
             [SDK / "System/Library/Frameworks/CoreFoundation.framework/CoreFoundation.tbd"], []),
            ("CoreGraphics", "/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics",
             [SDK / "System/Library/Frameworks/CoreGraphics.framework/CoreGraphics.tbd"], []),
            ("libobjc", "/usr/lib/libobjc.A.dylib", [SDK / "usr/lib/libobjc.A.tbd"],
             ["___objc_personality_v0", "_objc_begin_catch", "_objc_end_catch"]),
            ("libSystem", "/usr/lib/libSystem.B.dylib", [SDK / "usr/lib/libSystem.B.tbd"],
             ["dyld_stub_binder", "__NSConcreteStackBlock", "__NSConcreteGlobalBlock",
              "__Block_copy", "__Block_release", "__Unwind_Resume"]),
        ],
    )

    # 2. rw-patch-mg-screenclass (arm64 MH_EXECUTE, ZERO PrivateFrameworks)
    ld_wrap = tmp_dir / "ld-wrap"
    ld_wrap.mkdir()
    (ld_wrap / "ld").write_text("#!/usr/bin/env bash\nexec /usr/bin/ld64.lld \"$@\"\n")
    os.chmod(ld_wrap / "ld", 0o755)
    mg_out = out_dir / "rw-patch-mg-screenclass"
    run([
        CLANG, "-target", "arm64-apple-ios17.0", "-isysroot", str(SDK),
        f"-B{ld_wrap}", "-fuse-ld=lld", "-Os", "-std=c11", "-Wall", "-Wextra", "-Werror",
        "-D__API_AVAILABLE_PLATFORM_bridgeos(x)=ios,introduced=1.0",
        f"-I{SRC_DA}",
        str(MG_DIR / "rw_patch_mg_screenclass.c"), "-o", str(mg_out),
    ])

    print("\n=== SIGNING & AUDITS ===")
    for p in (dylib_out, mg_out):
        run([LDID, "-Cadhoc", "-Hsha256", "-S", str(p)])
        verify_macho_has_codesig(p)
        finfo = run(["file", str(p)], capture=True).strip()
        ot = run([OTOOL, "-L", str(p)], capture=True).strip()
        print(finfo)
        print(ot)
        if "PrivateFrameworks" in ot:
            sys.exit(f"REDLINE VIOLATION: PrivateFrameworks in {p}")


    # Keep generated executables in the build directory.

    m_nc = re.sub(r"//.*", "", re.sub(r"/\*.*?\*/", "", (SRC_DA / "RedwoodDisplayAlign.m").read_text(), flags=re.S))
    for forbidden in ("NSTimer", "dispatch_source_set_timer", "PrivateFrameworks"):
        assert forbidden not in m_nc, f"Forbidden token {forbidden} in RedwoodDisplayAlign.m"

    filter_plist = plistlib.dumps({"Filter": {"Bundles": ["com.apple.springboard"]}}, fmt=plistlib.FMT_XML)
    plist_out = out_dir / "RedwoodDisplayAlign.plist"
    plist_out.write_bytes(filter_plist)

    dylib_bytes = dylib_out.read_bytes()
    mg_bytes = mg_out.read_bytes()

    # 3. Deploy tar (relative to /var/jb)
    tar_path = out_dir / "display_align_deploy.tar"
    entries = [
        ("usr/lib/TweakInject/RedwoodDisplayAlign.dylib", 0o755, dylib_bytes),
        ("usr/lib/TweakInject/RedwoodDisplayAlign.plist", 0o644, filter_plist),
        ("usr/bin/rw-patch-mg-screenclass", 0o755, mg_bytes),
    ]
    with tarfile.open(tar_path, "w", format=tarfile.USTAR_FORMAT) as tf:
        for arcname, mode, data in entries:
            ti = tarfile.TarInfo(name=arcname)
            ti.mode = mode
            ti.uid = 0
            ti.gid = 0
            ti.mtime = FIXED_MTIME
            ti.size = len(data)
            tf.addfile(ti, io.BytesIO(data))

    audit_built_artifacts(out_dir, dylib_out, mg_out, tar_path)

    manifest = {
        "RedwoodDisplayAlign.dylib": {"size": len(dylib_bytes), "sha256": sha256_file(dylib_out)},
        "RedwoodDisplayAlign.plist": {"size": len(filter_plist), "sha256": sha256_file(plist_out)},
        "rw-patch-mg-screenclass": {"size": len(mg_bytes), "sha256": sha256_file(mg_out)},
        "display_align_deploy.tar": {"size": tar_path.stat().st_size, "sha256": sha256_file(tar_path)},
    }
    (out_dir / "manifest.json").write_text(json.dumps(manifest, indent=2) + "\n")
    print("\nDISPLAY_ALIGN_BUILT_OK:")
    print(json.dumps(manifest, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
