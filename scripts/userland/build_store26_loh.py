"""Shared link and signature checks for the sensors and settings builds."""
from __future__ import annotations

import argparse
import hashlib
import json
import re
import shutil
import struct
import subprocess
import sys
from pathlib import Path

TARGET_TRIPLE = "arm64e-apple-ios26.0"
PLATFORM_VER = ("26.0", "26.0")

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
    magic, cputype, cpusubtype, filetype, ncmds, _, _ = struct.unpack_from("<IIIIIII", b, 0)
    assert magic == 0xFEEDFACF, f"{p}: not 64-bit Mach-O ({hex(magic)})"
    assert cputype == 0x0100000C, f"{p}: expected CPU_TYPE_ARM64, got {hex(cputype)}"
    assert (cpusubtype & 0xFF) == 0x02, f"{p}: expected arm64e cpusubtype 2, got {hex(cpusubtype)}"
    assert filetype == 0x6, f"{p}: expected MH_DYLIB (6), got {filetype}"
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
    print(f"  verified arm64e MH_DYLIB + LC_CODE_SIGNATURE 0xFADE0CC0 OK: {p.name} ({len(b)} B)")


def parse_tbd_exports(tbd_path: Path) -> set[str]:
    text = tbd_path.read_text(errors="replace")
    syms: set[str] = set()
    sections = re.finditer(
        r"^\s*(symbols|objc-classes|objc-eh-types|objc-ivars|reexports)\s*:\s*\[([^\]]*)\]",
        text,
        re.MULTILINE | re.DOTALL,
    )
    for m in sections:
        kind = m.group(1)
        if kind == "reexports":
            continue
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
        "_kCF", "_kCM", "_kCV", "_kIO", "_kVT", "_kMTL", "_kCG", "_kCA", "_kSec", "_NS", "_UI",
        "_OBJC_CLASS_$_", "_OBJC_METACLASS_$_", "_OBJC_IVAR_$_", "_OBJC_EHTYPE_$_",
        "___CFConstantStringClassReference", "___stack_chk_guard",
        "__NSConcrete", "_mach_task_self_", "_vm_page_size",
        "___stderrp", "___stdoutp", "___stdinp", "__dispatch_main_q", "_environ",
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
    run([CLANG, "-target", TARGET_TRIPLE, "-c", str(s_file), "-o", str(o_file)])

    if is_libsystem:
        kern = stub_dir / tag / "usr/lib/system/libsystem_kernel.dylib"
        kern.parent.mkdir(parents=True, exist_ok=True)
        run([
            LD, "-dylib", "-arch", "arm64e", "-platform_version", "ios", *PLATFORM_VER,
            "-umbrella", "System",
            "-install_name", "/usr/lib/system/libsystem_kernel.dylib",
            str(o_file), "-o", str(kern),
        ])
        anc_s = stub_dir / f"{tag}_anchor.s"
        anc_o = stub_dir / f"{tag}_anchor.o"
        anc_s.write_text(".text\n.p2align 2\n.globl _libsystem_anchor\n_libsystem_anchor:\n    ret\n")
        run([CLANG, "-target", TARGET_TRIPLE, "-c", str(anc_s), "-o", str(anc_o)])
        run([
            LD, "-dylib", "-arch", "arm64e", "-platform_version", "ios", *PLATFORM_VER,
            "-syslibroot", str(stub_dir / tag),
            "-install_name", "/usr/lib/libSystem.B.dylib",
            "-reexport_library", str(kern),
            str(anc_o), "-o", str(out_path),
        ])
    else:
        cmd = [
            LD, "-dylib", "-arch", "arm64e", "-platform_version", "ios", *PLATFORM_VER,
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
    install_name: str,
    lib_specs: list[tuple[str, str, list[Path], list[str]]],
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

    libsystem_prefixes = (
        "___", "__", "_dispatch_", "_pthread_", "_dlopen", "_dlsym", "_dladdr", "__dyld_",
        "_arc4random", "_mach_", "_vm_", "_getprogname", "_getenv", "_getpid", "_geteuid",
        "_open", "_close", "_read", "_write", "_fstat", "_stat", "_lstat", "_access",
        "_fchmod", "_chmod", "_fsync", "_rename", "_unlink", "_mkdir", "_mkstemp",
        "_malloc", "_calloc", "_realloc", "_free", "_mem", "_str", "_snprintf", "_vsnprintf",
        "_sscanf", "_qsort", "_clock_gettime", "_time", "_usleep", "_sysctl", "_notify_",
        "_class_", "_method_", "_sel_", "_object_", "_imp_",
    )
    for s in list(unmatched):
        if s.startswith(("_objc_", "_OBJC_", "___objc_")):
            assigned["libobjc"].append(s)
            unmatched.remove(s)
        elif s.startswith(("_class_", "_method_", "_sel_", "_object_", "_imp_", "_protocol_")):
            assigned["libobjc"].append(s)
            unmatched.remove(s)
        elif s.startswith(libsystem_prefixes):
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
    build_stub_dylib(
        stub_dir, tag, "libSystem", "/usr/lib/libSystem.B.dylib",
        assigned["libSystem"], sys_path, None, is_libsystem=True,
    )

    link_libs = []
    for name, inst, _, _ in lib_specs:
        if name == "libSystem" or not assigned[name]:
            continue
        p = stub_dir / tag / f"{name}.dylib"
        build_stub_dylib(stub_dir, tag, name, inst, assigned[name], p, sys_path)
        link_libs.append(p)
    link_libs.append(sys_path)

    cmd = [
        LD, "-dylib", "-arch", "arm64e", "-platform_version", "ios", *PLATFORM_VER,
        "-syslibroot", str(stub_dir / tag),
        "-install_name", install_name,
        *[str(o) for o in obj_paths],
        *[str(l) for l in link_libs],
        "-o", str(out_path),
    ]
    run(cmd)


