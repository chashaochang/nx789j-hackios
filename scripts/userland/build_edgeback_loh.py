#!/usr/bin/env python3
"""
Build NX789J iOS 26.6.2 Android-style Edge-Back tweak & CLI inside `loh`:
  1. RedwoodEdgeBack.dylib (arm64e MH_DYLIB, 0 PrivateFrameworks)
  2. RedwoodEdgeBackApp.dylib (Fat universal arm64 + arm64e MH_DYLIB, 0 PrivateFrameworks)
  3. RedwoodEdgeBack.plist & RedwoodEdgeBackApp.plist
  4. PreferenceLoader plist (/var/jb/Library/PreferenceLoader/Preferences/RedwoodEdgeBack.plist)
  5. rw-edgebackctl (arm64 MH_EXECUTE, 0 PrivateFrameworks)
  6. edgeback_deploy.tar + com.redwood.edgeback_1.0.0_iphoneos-arm64.deb + manifest.json

Usage (inside loh):
  python3 scripts/userland/build_edgeback_loh.py [--out /tmp/edgeback-build]
"""
from __future__ import annotations

import argparse
import gzip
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
import time
from pathlib import Path
import tempfile
_scratch = tempfile.TemporaryDirectory(prefix='nx789j-build-')

REPO = Path(__file__).resolve().parents[2]
SRC_EB = REPO / "userland/edgeback"
KERNEL_SYS = REPO / "patches/xnu-12377/added/bsd/sys"

SDK = Path(os.environ.get("NX789J_SDK", "/opt/unixnu-linux/sdk/iPhoneOS.xnu.sdk"))
CLANG = os.environ.get("NX789J_CLANG", "/opt/unixnu-linux/llvm/bin/clang")
CLT = Path(os.environ.get("NX789J_CLT", "/opt/unixnu-linux/CommandLineTools/usr/bin"))
LD = str(CLT / "ld")
NM = str(CLT / "nm")
OTOOL = str(CLT / "otool")
LIPO = str(CLT / "lipo")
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


def _verify_thin_macho_codesig(b: bytes, off0: int, label: str) -> None:
    magic, _, _, _, ncmds, _, _ = struct.unpack_from("<IIIIIII", b, off0)
    assert magic == 0xFEEDFACF, f"{label}: not 64-bit Mach-O (magic={hex(magic)})"
    off = off0 + 32
    found = False
    for _ in range(ncmds):
        cmd, cmdsize = struct.unpack_from("<II", b, off)
        if cmd == 0x1D:
            doff, dsz = struct.unpack_from("<II", b, off + 8)
            cs_magic = struct.unpack_from(">I", b, off0 + doff)[0]
            assert cs_magic == 0xFADE0CC0 and dsz > 128, f"{label}: bad CS magic {hex(cs_magic)} sz={dsz}"
            found = True
            break
        off += cmdsize
    assert found, f"{label}: missing LC_CODE_SIGNATURE!"


def verify_macho_has_codesig(p: Path) -> None:
    b = p.read_bytes()
    magic_be = struct.unpack_from(">I", b, 0)[0]
    if magic_be == 0xCAFEBABE:
        _, nfat = struct.unpack_from(">II", b, 0)
        assert nfat >= 2, f"{p}: fat Mach-O expected >=2 slices, got {nfat}"
        arches: list[str] = []
        for idx in range(nfat):
            cputype, cpusub, off, size, _ = struct.unpack_from(">IIIII", b, 8 + idx * 20)
            assert off + size <= len(b), f"{p}: truncated slice {idx}"
            sub = f"0x{cpusub & 0xFF:x}"
            arches.append(f"cputype=0x{cputype:x}/sub={sub}")
            _verify_thin_macho_codesig(b, off, f"{p.name}[slice {idx}]")
        print(f"  verified Fat LC_CODE_SIGNATURE 0xFADE0CC0 OK ({nfat} slices: {', '.join(arches)}): {p.name} ({len(b)} B)")
    else:
        _verify_thin_macho_codesig(b, 0, p.name)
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
    arch: str = "arm64e",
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

    target = f"{arch}-apple-ios17.0"
    s_file = stub_dir / f"{tag}_{name}.s"
    o_file = stub_dir / f"{tag}_{name}.o"
    s_file.write_text("\n".join(lines) + "\n")
    run([CLANG, "-target", target, "-c", str(s_file), "-o", str(o_file)])

    if is_libsystem:
        kern = stub_dir / tag / "usr/lib/system/libsystem_kernel.dylib"
        kern.parent.mkdir(parents=True, exist_ok=True)
        run([
            LD, "-dylib", "-arch", arch, "-platform_version", "ios", "17.0", "17.0",
            "-umbrella", "System",
            "-install_name", "/usr/lib/system/libsystem_kernel.dylib",
            str(o_file), "-o", str(kern),
        ])
        anc_s = stub_dir / f"{tag}_anchor.s"
        anc_o = stub_dir / f"{tag}_anchor.o"
        anc_s.write_text(".text\n.globl _libsystem_anchor\n_libsystem_anchor:\n    ret\n")
        run([CLANG, "-target", target, "-c", str(anc_s), "-o", str(anc_o)])
        run([
            LD, "-dylib", "-arch", arch, "-platform_version", "ios", "17.0", "17.0",
            "-syslibroot", str(stub_dir / tag),
            "-install_name", "/usr/lib/libSystem.B.dylib",
            "-reexport_library", str(kern),
            str(anc_o), "-o", str(out_path),
        ])
    else:
        cmd = [
            LD, "-dylib", "-arch", arch, "-platform_version", "ios", "17.0", "17.0",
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
    arch: str = "arm64e",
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
    build_stub_dylib(stub_dir, tag, "libSystem", "/usr/lib/libSystem.B.dylib", assigned["libSystem"], sys_path, None, is_libsystem=True, arch=arch)

    link_libs = []
    for name, inst, _, _ in lib_specs:
        if name == "libSystem" or not assigned[name]:
            continue
        p = stub_dir / tag / f"{name}.dylib"
        build_stub_dylib(stub_dir, tag, name, inst, assigned[name], p, sys_path, arch=arch)
        link_libs.append(p)
    link_libs.append(sys_path)

    cmd = [LD, ld_mode, "-arch", arch, "-platform_version", "ios", "17.0", "17.0", "-syslibroot", str(stub_dir / tag)]
    if install_name:
        cmd += ["-install_name", install_name]
    cmd += [str(o) for o in obj_paths] + [str(l) for l in link_libs] + ["-o", str(out_path)]
    run(cmd)


def make_ar_member(name: str, data: bytes, mtime: int) -> bytes:
    header = (
        f"{name:<16}"
        f"{mtime:<12}"
        f"{0:<6}"
        f"{0:<6}"
        f"{'100644':<8}"
        f"{len(data):<10}"
        "`\n"
    ).encode("ascii")
    assert len(header) == 60
    pad = b"\n" if (len(data) % 2) == 1 else b""
    return header + data + pad


def make_tar_gz(entries: list[tuple[str, int, bool, bytes]]) -> bytes:
    buf = io.BytesIO()
    with gzip.GzipFile(fileobj=buf, mode="wb", mtime=FIXED_MTIME) as gz:
        with tarfile.open(fileobj=gz, mode="w", format=tarfile.USTAR_FORMAT) as tf:
            for arcname, mode, is_dir, data in entries:
                ti = tarfile.TarInfo(name=arcname)
                ti.uid = 0
                ti.gid = 0
                ti.uname = "root"
                ti.gname = "wheel"
                ti.mtime = FIXED_MTIME
                ti.mode = mode
                if is_dir:
                    ti.type = tarfile.DIRTYPE
                    ti.size = 0
                    tf.addfile(ti)
                else:
                    ti.type = tarfile.REGTYPE
                    ti.size = len(data)
                    tf.addfile(ti, io.BytesIO(data))
    return buf.getvalue()


def audit_built_artifacts(
    out_dir: Path,
    dylib_out: Path,
    app_dylib_out: Path,
    ctl_out: Path,
    tar_path: Path,
    deb_path: Path,
) -> None:
    filter_data = plistlib.loads((out_dir / "RedwoodEdgeBack.plist").read_bytes())
    assert filter_data == {"Filter": {"Bundles": ["com.apple.springboard"]}}, f"Bad filter plist: {filter_data}"
    app_filter_data = plistlib.loads((out_dir / "RedwoodEdgeBackApp.plist").read_bytes())
    assert app_filter_data == {"Filter": {"Classes": ["UIApplication"]}}, f"Bad app filter plist: {app_filter_data}"

    prefs = plistlib.loads((out_dir / "RedwoodEdgeBack.prefs.plist").read_bytes())
    items_by_key = {it["key"]: it for it in prefs.get("items", []) if "key" in it}
    expected_keys = {
        "enabled", "edgeMode", "visualStyle", "sensitivity", "dragDistance",
        "hapticStrength", "landscapeMode", "disableOnHome", "avoidKeyboard",
        "backToHomeAtRoot", "bottomExclusion",
    }
    assert set(items_by_key.keys()) == expected_keys, f"Prefs key mismatch: {set(items_by_key.keys())}"
    assert items_by_key["edgeMode"]["default"] == 1
    assert items_by_key["edgeMode"]["validValues"] == [0, 1, 2]
    assert items_by_key["visualStyle"]["default"] == 2
    assert items_by_key["visualStyle"]["validValues"] == [2, 0, 1]
    assert items_by_key["visualStyle"]["validTitles"] == [
        "流光弧形 · 液态玻璃 (推荐)",
        "流光弧形 · 经典暗色",
        "悬浮胶囊 · 经典安卓",
    ]
    assert items_by_key["sensitivity"]["default"] == 1
    assert items_by_key["sensitivity"]["validValues"] == [0, 1, 2]
    assert items_by_key["sensitivity"]["validTitles"] == [
        "较窄 (22 pt)",
        "标准 (34 pt · 推荐)",
        "极宽 (40 pt · 戴壳易触发)",
    ]
    assert items_by_key["dragDistance"]["default"] == 1
    assert items_by_key["dragDistance"]["validValues"] == [0, 1, 2]
    assert items_by_key["dragDistance"]["validTitles"] == [
        "轻快 (22 pt)",
        "标准 (28 pt · 推荐)",
        "防误触 (38 pt)",
    ]
    assert items_by_key["backToHomeAtRoot"]["default"] is True
    assert items_by_key["bottomExclusion"]["default"] == 0
    assert items_by_key["bottomExclusion"]["validValues"] == [0, 1, 2]
    assert len(items_by_key["bottomExclusion"]["validTitles"]) == 3

    expected_tar_modes = {
        "usr/lib/TweakInject/RedwoodEdgeBack.dylib": 0o755,
        "usr/lib/TweakInject/RedwoodEdgeBack.plist": 0o644,
        "usr/lib/TweakInject/RedwoodEdgeBackApp.dylib": 0o755,
        "usr/lib/TweakInject/RedwoodEdgeBackApp.plist": 0o644,
        "Library/PreferenceLoader/Preferences/RedwoodEdgeBack.plist": 0o644,
        "usr/bin/rw-edgebackctl": 0o755,
    }
    with tarfile.open(tar_path, "r") as tf:
        seen = {m.name: m.mode & 0o777 for m in tf.getmembers()}
        assert seen == expected_tar_modes, f"Tar members/modes mismatch: {seen}"

    deb_raw = deb_path.read_bytes()
    assert deb_raw.startswith(b"!<arch>\n")
    off = 8
    members: dict[str, bytes] = {}
    while off + 60 <= len(deb_raw):
        hdr = deb_raw[off : off + 60]
        name = hdr[:16].decode("ascii").strip()
        sz = int(hdr[48:58].decode("ascii").strip())
        off += 60
        members[name] = deb_raw[off : off + sz]
        off += sz + (sz & 1)
    assert {"debian-binary", "control.tar.gz", "data.tar.gz"}.issubset(members.keys())
    with tarfile.open(fileobj=io.BytesIO(members["data.tar.gz"]), mode="r:gz") as dtf:
        deb_files = {m.name: m.mode & 0o777 for m in dtf.getmembers() if m.isfile()}
        assert deb_files == {
            "./var/jb/usr/lib/TweakInject/RedwoodEdgeBack.dylib": 0o755,
            "./var/jb/usr/lib/TweakInject/RedwoodEdgeBack.plist": 0o644,
            "./var/jb/usr/lib/TweakInject/RedwoodEdgeBackApp.dylib": 0o755,
            "./var/jb/usr/lib/TweakInject/RedwoodEdgeBackApp.plist": 0o644,
            "./var/jb/Library/PreferenceLoader/Preferences/RedwoodEdgeBack.plist": 0o644,
            "./var/jb/usr/bin/rw-edgebackctl": 0o755,
        }, f"Deb file layout mismatch: {deb_files}"
    assert dylib_out.is_file() and app_dylib_out.is_file() and ctl_out.is_file()
    print("  verified plist keys/defaults, .tar, and .deb layout PASS")


def build_prefs_plist() -> bytes:
    return plistlib.dumps(
        {
            "entry": {
                "bundle": "Preferences",
                "cell": "PSLinkCell",
                "detail": "PSListController",
                "isController": True,
                "label": "侧滑返回",
            },
            "title": "侧滑返回",
            "items": [
                {
                    "cell": "PSGroupCell",
                    "label": "基础设置",
                    "footerText": "默认仅启用右侧边缘向左滑动触发系统返回，完整保留左侧边缘 iOS 原生左滑返回与侧边抽屉手势；亦可在下方实时切换为双侧触发（App 内轻量级层级识别，处于首页时侧滑可自动返回桌面，无需注销桌面）。",
                },
                {
                    "cell": "PSSwitchCell",
                    "default": True,
                    "defaults": "com.redwood.edgeback",
                    "key": "enabled",
                    "label": "启用安卓侧滑返回",
                    "PostNotification": "com.redwood.edgeback/reload",
                },
                {
                    "cell": "PSLinkListCell",
                    "detail": "PSListItemsController",
                    "default": 1,
                    "defaults": "com.redwood.edgeback",
                    "key": "edgeMode",
                    "label": "触发边缘",
                    "validTitles": ["双侧边缘 (左+右)", "仅右侧边缘 (推荐·保留左侧原生)", "仅左侧边缘"],
                    "validValues": [0, 1, 2],
                    "PostNotification": "com.redwood.edgeback/reload",
                },
                {
                    "cell": "PSLinkListCell",
                    "detail": "PSListItemsController",
                    "default": 2,
                    "defaults": "com.redwood.edgeback",
                    "key": "visualStyle",
                    "label": "视觉样式",
                    "validTitles": ["流光弧形 · 液态玻璃 (推荐)", "流光弧形 · 经典暗色", "悬浮胶囊 · 经典安卓"],
                    "validValues": [2, 0, 1],
                    "PostNotification": "com.redwood.edgeback/reload",
                },
                {
                    "cell": "PSGroupCell",
                    "label": "手感与震动",
                    "footerText": "支持快速甩动提前触发、回撤滞回取消，以及内核级线性马达（AW86927）微震反馈。",
                },
                {
                    "cell": "PSLinkListCell",
                    "detail": "PSListItemsController",
                    "default": 1,
                    "defaults": "com.redwood.edgeback",
                    "key": "sensitivity",
                    "label": "边缘触发宽度",
                    "validTitles": ["较窄 (22 pt)", "标准 (34 pt · 推荐)", "极宽 (40 pt · 戴壳易触发)"],
                    "validValues": [0, 1, 2],
                    "PostNotification": "com.redwood.edgeback/reload",
                },
                {
                    "cell": "PSLinkListCell",
                    "detail": "PSListItemsController",
                    "default": 1,
                    "defaults": "com.redwood.edgeback",
                    "key": "dragDistance",
                    "label": "触发滑动距离",
                    "validTitles": ["轻快 (22 pt)", "标准 (28 pt · 推荐)", "防误触 (38 pt)"],
                    "validValues": [0, 1, 2],
                    "PostNotification": "com.redwood.edgeback/reload",
                },
                {
                    "cell": "PSLinkListCell",
                    "detail": "PSListItemsController",
                    "default": 2,
                    "defaults": "com.redwood.edgeback",
                    "key": "hapticStrength",
                    "label": "线性马达震动反馈",
                    "validTitles": ["关闭", "轻柔", "适中 (推荐)", "清脆"],
                    "validValues": [0, 1, 2, 3],
                    "PostNotification": "com.redwood.edgeback/reload",
                },
                {
                    "cell": "PSGroupCell",
                    "label": "防误触保护",
                    "footerText": "在横屏游戏、控制中心及锁屏自动规避误触；应用内存在可返回的子页面、弹窗、搜索栏或网页历史时优先触发应用内返回，到达根页面后再自动退回桌面。可在 /private/var/hakios/edgeback_blacklist.txt 按 Bundle ID 排除指定 App。",
                },
                {
                    "cell": "PSLinkListCell",
                    "detail": "PSListItemsController",
                    "default": 1,
                    "defaults": "com.redwood.edgeback",
                    "key": "landscapeMode",
                    "label": "横屏防误触模式",
                    "validTitles": ["横屏禁用侧滑", "二次滑动确认 (推荐)", "直接生效"],
                    "validValues": [0, 1, 2],
                    "PostNotification": "com.redwood.edgeback/reload",
                },
                {
                    "cell": "PSSwitchCell",
                    "default": True,
                    "defaults": "com.redwood.edgeback",
                    "key": "disableOnHome",
                    "label": "主屏幕禁用侧滑",
                    "PostNotification": "com.redwood.edgeback/reload",
                },
                {
                    "cell": "PSSwitchCell",
                    "default": True,
                    "defaults": "com.redwood.edgeback",
                    "key": "avoidKeyboard",
                    "label": "避开系统键盘 (聚焦/锁屏)",
                    "PostNotification": "com.redwood.edgeback/reload",
                },
                {
                    "cell": "PSSwitchCell",
                    "default": True,
                    "defaults": "com.redwood.edgeback",
                    "key": "backToHomeAtRoot",
                    "label": "应用首页侧滑返回桌面",
                    "PostNotification": "com.redwood.edgeback/reload",
                },
                {
                    "cell": "PSLinkListCell",
                    "detail": "PSListItemsController",
                    "default": 0,
                    "defaults": "com.redwood.edgeback",
                    "key": "bottomExclusion",
                    "label": "底部防误触保护区",
                    "validTitles": ["标准 (底部 12%·底栏区)", "加高 (底部 22%·避开底栏)", "键盘避让高度 (底部 40%·全 App 生效)"],
                    "validValues": [0, 1, 2],
                    "PostNotification": "com.redwood.edgeback/reload",
                },
            ],
        },
        fmt=plistlib.FMT_XML,
    )


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", default="/tmp/edgeback-build", help="Output directory for build artifacts")
    args = ap.parse_args()

    out_dir = Path(args.out)
    tmp_dir = Path(_scratch.name) / "work"
    stub_dir = tmp_dir / "stubs"
    tmp_dir.mkdir(parents=True)
    stub_dir.mkdir(parents=True)
    out_dir.mkdir(parents=True, exist_ok=True)
    assert Path(LDID).is_file(), f"Missing ldid: {LDID}"

    # 1. RedwoodEdgeBack.dylib (arm64e MH_DYLIB, ZERO PrivateFrameworks)
    eb_obj = tmp_dir / "RedwoodEdgeBack.o"
    run([
        CLANG, "-target", "arm64e-apple-ios17.0", "-isysroot", str(SDK),
        "-Os", "-fPIC", "-fobjc-arc", "-fblocks",
        "-Wall", "-Wextra", "-Werror",
        "-D__API_AVAILABLE_PLATFORM_bridgeos(x)=ios,introduced=1.0",
        f"-I{SRC_EB}", f"-I{KERNEL_SYS}",
        "-c", str(SRC_EB / "RedwoodEdgeBack.m"), "-o", str(eb_obj),
    ])

    dylib_out = out_dir / "RedwoodEdgeBack.dylib"
    link_arm64e_with_stubs(
        stub_dir, "edgeback", [eb_obj], dylib_out, "-dylib",
        "/var/jb/usr/lib/TweakInject/RedwoodEdgeBack.dylib",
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
            ("libobjc", "/usr/lib/libobjc.A.dylib", [SDK / "usr/lib/libobjc.A.tbd"], ["___objc_personality_v0"]),
            ("libSystem", "/usr/lib/libSystem.B.dylib", [SDK / "usr/lib/libSystem.B.tbd"],
             ["dyld_stub_binder", "__NSConcreteStackBlock", "__NSConcreteGlobalBlock", "__Block_copy", "__Block_release"]),
        ],
    )

    # 1b. RedwoodEdgeBackApp.dylib (Fat universal arm64 + arm64e MH_DYLIB, ZERO PrivateFrameworks)
    app_lib_specs = [
        ("UIKit", "/System/Library/Frameworks/UIKit.framework/UIKit",
         [SDK / "System/Library/Frameworks/UIKit.framework/UIKit.tbd"], []),
        ("Foundation", "/System/Library/Frameworks/Foundation.framework/Foundation",
         [SDK / "System/Library/Frameworks/Foundation.framework/Foundation.tbd"], []),
        ("CoreFoundation", "/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation",
         [SDK / "System/Library/Frameworks/CoreFoundation.framework/CoreFoundation.tbd"], []),
        ("CoreGraphics", "/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics",
         [SDK / "System/Library/Frameworks/CoreGraphics.framework/CoreGraphics.tbd"], []),
        ("libobjc", "/usr/lib/libobjc.A.dylib", [SDK / "usr/lib/libobjc.A.tbd"], ["___objc_personality_v0"]),
        ("libSystem", "/usr/lib/libSystem.B.dylib", [SDK / "usr/lib/libSystem.B.tbd"],
         ["dyld_stub_binder", "__NSConcreteStackBlock", "__NSConcreteGlobalBlock", "__Block_copy", "__Block_release"]),
    ]
    app_slices: list[Path] = []
    for arch in ("arm64", "arm64e"):
        app_eb_obj = tmp_dir / f"RedwoodEdgeBackApp.{arch}.o"
        prefs_ui_obj = tmp_dir / f"RedwoodEdgeBackPrefsUI.{arch}.o"
        for src_name, obj_path in (
            ("RedwoodEdgeBackApp.m", app_eb_obj),
            ("RedwoodEdgeBackPrefsUI.m", prefs_ui_obj),
        ):
            run([
                CLANG, "-target", f"{arch}-apple-ios17.0", "-isysroot", str(SDK),
                "-Os", "-fPIC", "-fobjc-arc", "-fblocks",
                "-Wall", "-Wextra", "-Werror",
                "-D__API_AVAILABLE_PLATFORM_bridgeos(x)=ios,introduced=1.0",
                f"-I{SRC_EB}",
                "-c", str(SRC_EB / src_name), "-o", str(obj_path),
            ])
        slice_out = tmp_dir / f"RedwoodEdgeBackApp.{arch}.dylib"
        link_arm64e_with_stubs(
            stub_dir, f"edgeback_app_{arch}", [app_eb_obj, prefs_ui_obj], slice_out, "-dylib",
            "/var/jb/usr/lib/TweakInject/RedwoodEdgeBackApp.dylib",
            app_lib_specs, arch=arch,
        )
        run([LDID, "-Cadhoc", "-Hsha256", "-S", str(slice_out)])
        verify_macho_has_codesig(slice_out)
        ot_slice = run([OTOOL, "-L", str(slice_out)], capture=True).strip()
        if "PrivateFrameworks" in ot_slice:
            sys.exit(f"REDLINE VIOLATION: PrivateFrameworks in {slice_out}")
        app_slices.append(slice_out)

    app_dylib_out = out_dir / "RedwoodEdgeBackApp.dylib"
    run([LIPO, "-create", str(app_slices[0]), str(app_slices[1]), "-output", str(app_dylib_out)])

    # 2. rw-edgebackctl (arm64 MH_EXECUTE, ZERO PrivateFrameworks)
    ld_wrap = tmp_dir / "ld-wrap"
    ld_wrap.mkdir()
    (ld_wrap / "ld").write_text("#!/usr/bin/env bash\nexec /usr/bin/ld64.lld \"$@\"\n")
    os.chmod(ld_wrap / "ld", 0o755)
    ctl_out = out_dir / "rw-edgebackctl"
    run([
        CLANG, "-target", "arm64-apple-ios17.0", "-isysroot", str(SDK),
        f"-B{ld_wrap}", "-fuse-ld=lld", "-Os", "-std=c11", "-Wall", "-Wextra", "-Werror",
        "-D__API_AVAILABLE_PLATFORM_bridgeos(x)=ios,introduced=1.0",
        f"-I{KERNEL_SYS}",
        str(SRC_EB / "rw_edgebackctl.c"), "-o", str(ctl_out),
    ])

    print("\n=== SIGNING & AUDITS ===")
    for p in (dylib_out, ctl_out):
        run([LDID, "-Cadhoc", "-Hsha256", "-S", str(p)])
    for p in (dylib_out, app_dylib_out, ctl_out):
        verify_macho_has_codesig(p)
        finfo = run(["file", str(p)], capture=True).strip()
        ot = run([OTOOL, "-arch", "all", "-L", str(p)], capture=True).strip()
        print(finfo)
        print(ot)
        if "PrivateFrameworks" in ot:
            sys.exit(f"REDLINE VIOLATION: PrivateFrameworks in {p}")
    for mname in ("RedwoodEdgeBack.m", "RedwoodEdgeBackApp.m", "RedwoodEdgeBackPrefsUI.m", "RedwoodEdgeBackPrefsUI.h"):
        sb_nc = re.sub(r"//.*", "", re.sub(r"/\*.*?\*/", "", (SRC_EB / mname).read_text(), flags=re.S))
        assert "PrivateFrameworks" not in sb_nc, f"Forbidden PrivateFrameworks in {mname}"
        for forbidden in ("NSTimer", "dispatch_source_set_timer"):
            assert forbidden not in sb_nc, f"Forbidden timer API {forbidden} in {mname}"

    filter_plist = plistlib.dumps({"Filter": {"Bundles": ["com.apple.springboard"]}}, fmt=plistlib.FMT_XML)
    app_filter_plist = plistlib.dumps({"Filter": {"Classes": ["UIApplication"]}}, fmt=plistlib.FMT_XML)
    prefs_plist = build_prefs_plist()
    dylib_bytes = dylib_out.read_bytes()
    app_dylib_bytes = app_dylib_out.read_bytes()
    ctl_bytes = ctl_out.read_bytes()

    (out_dir / "RedwoodEdgeBack.plist").write_bytes(filter_plist)
    (out_dir / "RedwoodEdgeBackApp.plist").write_bytes(app_filter_plist)
    (out_dir / "RedwoodEdgeBack.prefs.plist").write_bytes(prefs_plist)

    # 3. Deploy tar (relative to /var/jb)
    tar_path = out_dir / "edgeback_deploy.tar"
    entries = [
        ("usr/lib/TweakInject/RedwoodEdgeBack.dylib", 0o755, dylib_bytes),
        ("usr/lib/TweakInject/RedwoodEdgeBack.plist", 0o644, filter_plist),
        ("usr/lib/TweakInject/RedwoodEdgeBackApp.dylib", 0o755, app_dylib_bytes),
        ("usr/lib/TweakInject/RedwoodEdgeBackApp.plist", 0o644, app_filter_plist),
        ("Library/PreferenceLoader/Preferences/RedwoodEdgeBack.plist", 0o644, prefs_plist),
        ("usr/bin/rw-edgebackctl", 0o755, ctl_bytes),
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

    # 4. Rootless .deb for Sileo / dpkg
    installed_kb = max(1, (len(dylib_bytes) + len(app_dylib_bytes) + len(ctl_bytes) + len(filter_plist) + len(app_filter_plist) + len(prefs_plist) + 1023) // 1024)
    control_text = (
        "Package: com.redwood.edgeback\n"
        "Name: 安卓全局侧滑返回 (EdgeBack)\n"
        "Version: 1.0.0\n"
        "Architecture: iphoneos-arm64\n"
        "Description: 零 App 注入的原生安卓风格全局侧滑返回（内核级防误触状态机 + SpringBoard 120Hz 流光/胶囊视觉反馈 + AW86927 线性马达微震 + 设置面板实时调节）。\n"
        "Maintainer: NX789J-iOS26\n"
        "Author: NX789J-iOS26\n"
        "Section: Tweaks\n"
        "Depends: ellekit (>= 1.0), preferenceloader\n"
        f"Installed-Size: {installed_kb}\n"
    ).encode("utf-8")

    control_tar_gz = make_tar_gz([
        ("./", 0o755, True, b""),
        ("./control", 0o644, False, control_text),
    ])
    data_tar_gz = make_tar_gz([
        ("./", 0o755, True, b""),
        ("./var/", 0o755, True, b""),
        ("./var/jb/", 0o755, True, b""),
        ("./var/jb/usr/", 0o755, True, b""),
        ("./var/jb/usr/bin/", 0o755, True, b""),
        ("./var/jb/usr/bin/rw-edgebackctl", 0o755, False, ctl_bytes),
        ("./var/jb/usr/lib/", 0o755, True, b""),
        ("./var/jb/usr/lib/TweakInject/", 0o755, True, b""),
        ("./var/jb/usr/lib/TweakInject/RedwoodEdgeBack.dylib", 0o755, False, dylib_bytes),
        ("./var/jb/usr/lib/TweakInject/RedwoodEdgeBack.plist", 0o644, False, filter_plist),
        ("./var/jb/usr/lib/TweakInject/RedwoodEdgeBackApp.dylib", 0o755, False, app_dylib_bytes),
        ("./var/jb/usr/lib/TweakInject/RedwoodEdgeBackApp.plist", 0o644, False, app_filter_plist),
        ("./var/jb/Library/", 0o755, True, b""),
        ("./var/jb/Library/PreferenceLoader/", 0o755, True, b""),
        ("./var/jb/Library/PreferenceLoader/Preferences/", 0o755, True, b""),
        ("./var/jb/Library/PreferenceLoader/Preferences/RedwoodEdgeBack.plist", 0o644, False, prefs_plist),
    ])
    now = int(time.time())
    deb_bytes = (
        b"!<arch>\n"
        + make_ar_member("debian-binary", b"2.0\n", now)
        + make_ar_member("control.tar.gz", control_tar_gz, now)
        + make_ar_member("data.tar.gz", data_tar_gz, now)
    )
    deb_path = out_dir / "com.redwood.edgeback_1.0.0_iphoneos-arm64.deb"
    deb_path.write_bytes(deb_bytes)

    audit_built_artifacts(out_dir, dylib_out, app_dylib_out, ctl_out, tar_path, deb_path)

    manifest = {
        "RedwoodEdgeBack.dylib": {"size": len(dylib_bytes), "sha256": sha256_file(dylib_out)},
        "RedwoodEdgeBackApp.dylib": {"size": len(app_dylib_bytes), "sha256": sha256_file(app_dylib_out)},
        "rw-edgebackctl": {"size": len(ctl_bytes), "sha256": sha256_file(ctl_out)},
        "edgeback_deploy.tar": {"size": tar_path.stat().st_size, "sha256": sha256_file(tar_path)},
        "com.redwood.edgeback_1.0.0_iphoneos-arm64.deb": {"size": len(deb_bytes), "sha256": sha256_file(deb_path)},
    }
    (out_dir / "manifest.json").write_text(json.dumps(manifest, indent=2) + "\n")
    print("\nEDGEBACK_USERLAND_BUILT_OK:")
    print(json.dumps(manifest, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
