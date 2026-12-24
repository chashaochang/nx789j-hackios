#!/usr/bin/env python3
"""
Build & ldid-sign NX789J RedMagicControl.app (「红魔控制台」) + rw-gamectl in loh:
  1. RedMagicControl.app/ (arm64e MH_EXECUTE, public UIKit/QuartzCore/CoreGraphics ONLY,
     0 PrivateFrameworks, Light/Dark adaptive, 2x-supersampled AppIcon PNGs)
  2. rw-gamectl (arm64 MH_EXECUTE, 0 PrivateFrameworks, setuid-root 4755 helper + /usr/bin symlink)
Packs $NX789J_OUT/redmagic_control_deploy.tar (default: <repo>/out/redmagic-control-build).
"""
import io
import os
import plistlib
import re
import shutil
import subprocess
import sys
import tarfile
from pathlib import Path
import tempfile
_scratch = tempfile.TemporaryDirectory(prefix='nx789j-build-')

REPO = Path(__file__).resolve().parents[2]
SRC = REPO / "userland/redmagic_control"
ASSETS = Path(os.environ.get("NX789J_ASSETS", SRC / "assets"))
OUT = Path(os.environ.get("NX789J_OUT", str(REPO / "out/redmagic-control-build")))
SDK = Path(os.environ.get("NX789J_SDK", "/opt/unixnu-linux/sdk/iPhoneOS.xnu.sdk"))
CLANG = os.environ.get("NX789J_CLANG", "/opt/unixnu-linux/llvm/bin/clang")
CLT = Path(os.environ.get("NX789J_CLT", "/opt/unixnu-linux/CommandLineTools/usr/bin"))
LD = str(CLT / "ld")
NM = str(CLT / "nm")
OTOOL = str(CLT / "otool")
LDID = os.environ.get("NX789J_LDID", shutil.which("ldid") or "/usr/local/bin/ldid")

TMP = Path(_scratch.name) / "work"
STUB_DIR = TMP / "stubs"


def run(cmd, capture=False):
    if capture:
        return subprocess.run(cmd, check=True, capture_output=True, text=True).stdout
    print("+", " ".join(str(c) for c in cmd), flush=True)
    subprocess.run(cmd, check=True)
    return ""


def parse_tbd_exports(tbd_path: Path):
    text = tbd_path.read_text(errors="replace")
    syms = set()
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
        "_kCF", "_kCM", "_kCV", "_kIO", "_kVT", "_kMTL", "_kCG", "_kCA",
        "_NS", "_UI",
        "_OBJC_CLASS_$_", "_OBJC_METACLASS_$_", "_OBJC_IVAR_$_", "_OBJC_EHTYPE_$_",
        "___CFConstantStringClassReference", "___stack_chk_guard",
        "__NSConcrete", "_mach_task_self_", "___stderrp", "___stdoutp", "___stdinp",
        "__dispatch_main_q", "_environ",
    )
    return sym.startswith(prefixes)


def build_stub_dylib(tag: str, name: str, install_name: str, syms, out_path: Path, dep_sys: Path | None, is_libsystem=False):
    out_path.parent.mkdir(parents=True, exist_ok=True)
    text_syms = sorted(s for s in syms if not is_data_symbol(s))
    data_syms = sorted(s for s in syms if is_data_symbol(s))
    lines = []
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

    s_file = STUB_DIR / f"{tag}_{name}.s"
    o_file = STUB_DIR / f"{tag}_{name}.o"
    s_file.write_text("\n".join(lines) + "\n")
    run([CLANG, "-target", "arm64e-apple-ios26.0", "-c", str(s_file), "-o", str(o_file)])

    if is_libsystem:
        kern = STUB_DIR / tag / "usr/lib/system/libsystem_kernel.dylib"
        kern.parent.mkdir(parents=True, exist_ok=True)
        run([
            LD, "-dylib", "-arch", "arm64e", "-platform_version", "ios", "26.0", "26.0",
            "-umbrella", "System",
            "-install_name", "/usr/lib/system/libsystem_kernel.dylib",
            str(o_file), "-o", str(kern),
        ])
        anc_s = STUB_DIR / f"{tag}_anchor.s"
        anc_o = STUB_DIR / f"{tag}_anchor.o"
        anc_s.write_text(".text\n.globl _libsystem_anchor\n_libsystem_anchor:\n    ret\n")
        run([CLANG, "-target", "arm64e-apple-ios26.0", "-c", str(anc_s), "-o", str(anc_o)])
        run([
            LD, "-dylib", "-arch", "arm64e", "-platform_version", "ios", "26.0", "26.0",
            "-syslibroot", str(STUB_DIR / tag),
            "-install_name", "/usr/lib/libSystem.B.dylib",
            "-reexport_library", str(kern),
            str(anc_o), "-o", str(out_path),
        ])
    else:
        cmd = [
            LD, "-dylib", "-arch", "arm64e", "-platform_version", "ios", "26.0", "26.0",
            "-syslibroot", str(STUB_DIR / tag),
            "-install_name", install_name,
            str(o_file),
        ]
        if dep_sys is not None:
            cmd.append(str(dep_sys))
        cmd += ["-o", str(out_path)]
        run(cmd)


def link_arm64e_with_stubs(tag: str, obj_paths: list[Path], out_path: Path, ld_mode: str, lib_specs):
    defined = set()
    undef = set()
    for obj in obj_paths:
        out = run([NM, "-g", str(obj)], capture=True)
        for line in out.splitlines():
            parts = line.strip().split()
            if len(parts) == 2 and parts[0] == "U":
                undef.add(parts[1])
            elif len(parts) >= 3 and parts[1] != "U":
                defined.add(parts[2])
    external = sorted(undef - defined)

    tbd_maps = {}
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

    assigned = {name: [] for name, _, _, _ in lib_specs}
    unmatched = []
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
            if s.startswith(("_objc_", "_OBJC_")):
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
            print(f"  {name:18s} ({inst}): {len(assigned[name])} syms")

    sys_path = STUB_DIR / tag / "usr/lib/libSystem.B.dylib"
    build_stub_dylib(tag, "libSystem", "/usr/lib/libSystem.B.dylib", assigned["libSystem"], sys_path, None, is_libsystem=True)

    link_libs = []
    for name, inst, _, _ in lib_specs:
        if name == "libSystem" or not assigned[name]:
            continue
        p = STUB_DIR / tag / f"{name}.dylib"
        build_stub_dylib(tag, name, inst, assigned[name], p, sys_path)
        link_libs.append(p)
    link_libs.append(sys_path)

    cmd = [LD, ld_mode, "-arch", "arm64e", "-platform_version", "ios", "26.0", "26.0",
           "-syslibroot", str(STUB_DIR / tag)]
    cmd += [str(o) for o in obj_paths] + [str(l) for l in link_libs] + ["-o", str(out_path)]
    run(cmd)


ASSET_FILES = [
    "AppIcon60x60@3x.png",
    "AppIcon60x60@2x.png",
    "rmc_turbine_rotor@3x.png",
    "rmc_chassis_back@3x.png",
    "rmc_mode_balanced@3x.png",
    "rmc_mode_perf@3x.png",
    "rmc_mode_gaming@3x.png",
    "rmc_mode_diablo@3x.png",
]


def main():
    for fname in ASSET_FILES:
        if not (ASSETS / fname).is_file():
            sys.exit(f"Set NX789J_ASSETS to the directory with the eight required PNG files. Missing {fname}")
    if not SDK.is_dir():
        sys.exit(f"Missing iPhoneOS SDK: {SDK} (set NX789J_SDK)")
    if not Path(LDID).is_file():
        sys.exit(f"Missing ldid: {LDID} (set NX789J_LDID; Linux codesign is a no-op stub!)")
    TMP.mkdir(parents=True)
    STUB_DIR.mkdir(parents=True)
    OUT.mkdir(parents=True, exist_ok=True)

    # 1. Compile RedMagicControl.m (arm64e MH_EXECUTE, SDK 26.0 Liquid Glass, ZERO PrivateFrameworks)
    app_obj = TMP / "RedMagicControl.o"
    run([
        CLANG, "-target", "arm64e-apple-ios26.0", "-isysroot", str(SDK),
        "-O2", "-fobjc-arc", "-fblocks", "-Wall", "-Wextra", "-Werror",
        "-D__API_AVAILABLE_PLATFORM_bridgeos(x)=ios,introduced=1.0",
        f"-I{SRC}", "-c", str(SRC / "RedMagicControl.m"), "-o", str(app_obj),
    ])
    app_bin = OUT / "RedMagicControl"
    link_arm64e_with_stubs(
        "rmcapp", [app_obj], app_bin, "-execute",
        [
            ("UIKit", "/System/Library/Frameworks/UIKit.framework/UIKit", [SDK / "System/Library/Frameworks/UIKit.framework/UIKit.tbd"], []),
            ("Foundation", "/System/Library/Frameworks/Foundation.framework/Foundation", [SDK / "System/Library/Frameworks/Foundation.framework/Foundation.tbd"], []),
            ("CoreFoundation", "/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation", [SDK / "System/Library/Frameworks/CoreFoundation.framework/CoreFoundation.tbd"], []),
            ("QuartzCore", "/System/Library/Frameworks/QuartzCore.framework/QuartzCore", [SDK / "System/Library/Frameworks/QuartzCore.framework/QuartzCore.tbd"], []),
            ("CoreGraphics", "/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", [SDK / "System/Library/Frameworks/CoreGraphics.framework/CoreGraphics.tbd"], []),
            ("libobjc", "/usr/lib/libobjc.A.dylib", [SDK / "usr/lib/libobjc.A.tbd"], []),
            ("libSystem", "/usr/lib/libSystem.B.dylib", [SDK / "usr/lib/libSystem.B.tbd"], ["dyld_stub_binder", "__NSConcreteStackBlock", "__NSConcreteGlobalBlock", "__Block_copy", "__Block_release"]),
        ],
    )

    # 2. Compile rw-gamectl (arm64 MH_EXECUTE, ZERO PrivateFrameworks)
    ld_wrap = TMP / "ld-wrap"
    ld_wrap.mkdir()
    (ld_wrap / "ld").write_text("#!/usr/bin/env bash\nexec /usr/bin/ld64.lld \"$@\"\n")
    os.chmod(ld_wrap / "ld", 0o755)
    ctl_bin = OUT / "rw-gamectl"
    run([
        CLANG, "-target", "arm64-apple-ios17.0", "-isysroot", str(SDK),
        f"-B{ld_wrap}", "-fuse-ld=lld", "-Os", "-std=c11", "-Wall", "-Wextra", "-Werror",
        "-D__API_AVAILABLE_PLATFORM_bridgeos(x)=ios,introduced=1.0",
        f"-I{SRC}", str(SRC / "rw_gamectl.c"), "-o", str(ctl_bin),
    ])

    # 3. Strip + REAL ldid signing
    run([str(CLT / "strip"), "-x", str(app_bin), str(ctl_bin)])
    ent_xml = plistlib.dumps(
        {
            "platform-application": True,
            "com.apple.private.security.no-sandbox": True,
            "com.apple.private.security.sandbox": False,
            "com.apple.private.security.no-container": True,
            "com.apple.private.security.container-required": False,
        },
        fmt=plistlib.FMT_XML,
    )
    ent_path = TMP / "entitlements.plist"
    ent_path.write_bytes(ent_xml)
    run([LDID, "-Cadhoc", "-Hsha256", f"-S{ent_path}", "-Icom.nx789j.redmagiccontrol", str(app_bin)])
    run([LDID, "-Cadhoc", "-Hsha256", "-S", "-Icom.nx789j.gamectl", str(ctl_bin)])

    # 4. Audits: ZERO PrivateFrameworks + LC_BUILD_VERSION sdk 26.0
    print("\n=== AUDITS ===")
    for p in (app_bin, ctl_bin):
        print(run(["file", str(p)], capture=True).strip())
        ot = run([OTOOL, "-L", str(p)], capture=True).strip()
        print(ot)
        if "PrivateFrameworks" in ot:
            sys.exit(f"REDLINE VIOLATION: PrivateFrameworks linked in {p}")
    bv = run([OTOOL, "-l", str(app_bin)], capture=True)
    for m in re.finditer(r"cmd LC_BUILD_VERSION(?:\n.*){0,5}", bv):
        print(m.group(0))
        if "sdk 26.0" not in m.group(0):
            sys.exit("REDLINE VIOLATION: RedMagicControl missing LC_BUILD_VERSION sdk 26.0")

    # 5. Bundle AI-generated flagship artwork from userland/redmagic_control/assets/
    for fname in ASSET_FILES:
        ap = ASSETS / fname
        if not ap.is_file():
            sys.exit(f"MISSING ASSET: {ap}")

    # 6. Info.plist (iOS 26 Liquid Glass active: NO UIDesignRequiresCompatibility, Dark cockpit)
    info_plist = plistlib.dumps(
        {
            "CFBundleDevelopmentRegion": "zh_CN",
            "CFBundleDisplayName": "红魔控制台",
            "CFBundleExecutable": "RedMagicControl",
            "CFBundleIdentifier": "com.nx789j.redmagiccontrol",
            "CFBundleInfoDictionaryVersion": "6.0",
            "CFBundleName": "红魔控制台",
            "CFBundlePackageType": "APPL",
            "CFBundleShortVersionString": "2.0",
            "CFBundleVersion": "2",
            "CFBundleIconFiles": ["AppIcon60x60@3x.png", "AppIcon60x60@2x.png"],
            "DTPlatformName": "iphoneos",
            "DTPlatformVersion": "26.6",
            "DTSDKName": "iphoneos26.6",
            "LSRequiresIPhoneOS": True,
            "MinimumOSVersion": "26.0",
            "UIDeviceFamily": [1],
            "UILaunchScreen": {},
            "UIRequiredDeviceCapabilities": ["arm64e"],
            "UISupportedInterfaceOrientations": ["UIInterfaceOrientationPortrait"],
            "UIUserInterfaceStyle": "Dark",
        },
        fmt=plistlib.FMT_XML,
    )

    entries = [
        ("Applications/RedMagicControl.app/RedMagicControl", 0o755, app_bin.read_bytes()),
        ("Applications/RedMagicControl.app/Info.plist", 0o644, info_plist),
        ("usr/libexec/rw-gamectl", 0o4755, ctl_bin.read_bytes()),
        ("usr/bin/rw-gamectl", 0o755, ctl_bin.read_bytes()),
    ]
    for fname in ASSET_FILES:
        entries.append((f"Applications/RedMagicControl.app/{fname}", 0o644, (ASSETS / fname).read_bytes()))
    tar_path = OUT / "redmagic_control_deploy.tar"
    with tarfile.open(tar_path, "w", format=tarfile.USTAR_FORMAT) as tf:
        for arcname, mode, data in entries:
            ti = tarfile.TarInfo(name=arcname)
            ti.mode = mode
            ti.uid = 0
            ti.gid = 0
            ti.size = len(data)
            tf.addfile(ti, io.BytesIO(data))
    print(f"REDMAGIC_CONTROL_BUILT_AND_SIGNED_OK: {tar_path} ({tar_path.stat().st_size} B)")


if __name__ == "__main__":
    main()
