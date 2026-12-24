#!/usr/bin/env python3
"""
Build NX789J iOS 26.6.2 native Control Center Cooling Fan module in loh:
  1. RedwoodFanModule.bundle/ (arm64e MH_BUNDLE + Info.plist + loctable + lproj)
  2. RedwoodCCFanSupport.dylib (arm64e MH_DYLIB, 0 PrivateFrameworks) + .plist
  3. rw-fanctl (arm64 MH_EXECUTE, 0 PrivateFrameworks)
Packs cc_fan_deploy.tar ready for extraction at / on the phone.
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
SRC = REPO / "userland/cc_fan"
OUT = Path(os.environ.get("NX789J_OUT", REPO / "out/cc-fan-build"))
SDK = Path(os.environ["NX789J_SDK"])
LDID = os.environ["NX789J_LDID"]
CLANG = "/opt/unixnu-linux/llvm/bin/clang"
CLT = Path("/opt/unixnu-linux/CommandLineTools/usr/bin")
LD = str(CLT / "ld")
NM = str(CLT / "nm")
OTOOL = str(CLT / "otool")

TMP = Path(_scratch.name) / "work"
STUB_DIR = TMP / "stubs"

CONTROLCENTERUIKIT_STUB_M = """\
#import <UIKit/UIKit.h>

@interface CCUIButtonModuleViewController : UIViewController
@end
@implementation CCUIButtonModuleViewController
@end

@interface CCUIMenuModuleViewController : CCUIButtonModuleViewController
@end
@implementation CCUIMenuModuleViewController
@end

@interface CCUIMenuModuleItem : NSObject
@end
@implementation CCUIMenuModuleItem
@end

@interface CCUIStatusUpdate : NSObject
@end
@implementation CCUIStatusUpdate
@end

@interface CCUIContentModuleContext : NSObject
@end
@implementation CCUIContentModuleContext
@end
"""


def run(cmd, capture=False):
    if capture:
        r = subprocess.run(cmd, check=True, capture_output=True, text=True)
        return r.stdout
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
        "_kCF", "_kCM", "_kCV", "_kIO", "_kVT", "_kMTL", "_kCG", "_NS", "_UI",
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
    run([CLANG, "-target", "arm64e-apple-ios17.0", "-c", str(s_file), "-o", str(o_file)])

    if is_libsystem:
        kern = STUB_DIR / tag / "usr/lib/system/libsystem_kernel.dylib"
        kern.parent.mkdir(parents=True, exist_ok=True)
        run([
            LD, "-dylib", "-arch", "arm64e", "-platform_version", "ios", "17.0", "17.0",
            "-umbrella", "System",
            "-install_name", "/usr/lib/system/libsystem_kernel.dylib",
            str(o_file), "-o", str(kern),
        ])
        anc_s = STUB_DIR / f"{tag}_anchor.s"
        anc_o = STUB_DIR / f"{tag}_anchor.o"
        anc_s.write_text(".text\n.globl _libsystem_anchor\n_libsystem_anchor:\n    ret\n")
        run([CLANG, "-target", "arm64e-apple-ios17.0", "-c", str(anc_s), "-o", str(anc_o)])
        run([
            LD, "-dylib", "-arch", "arm64e", "-platform_version", "ios", "17.0", "17.0",
            "-syslibroot", str(STUB_DIR / tag),
            "-install_name", "/usr/lib/libSystem.B.dylib",
            "-reexport_library", str(kern),
            str(anc_o), "-o", str(out_path),
        ])
    else:
        cmd = [
            LD, "-dylib", "-arch", "arm64e", "-platform_version", "ios", "17.0", "17.0",
            "-syslibroot", str(STUB_DIR / tag),
            "-install_name", install_name,
            str(o_file),
        ]
        if dep_sys is not None:
            cmd.append(str(dep_sys))
        cmd += ["-o", str(out_path)]
        run(cmd)


def link_arm64e_with_stubs(tag: str, obj_paths: list[Path], out_path: Path, ld_mode: str, install_name: str | None, lib_specs):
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
            print(f"  {name:20s} ({inst}): {len(assigned[name])} syms")

    sys_path = STUB_DIR / tag / "usr/lib/libSystem.B.dylib"
    build_stub_dylib(tag, "libSystem", "/usr/lib/libSystem.B.dylib", assigned["libSystem"], sys_path, None, is_libsystem=True)

    link_libs = []
    for name, inst, _, _ in lib_specs:
        if name == "libSystem":
            continue
        if not assigned[name]:
            continue
        p = STUB_DIR / tag / f"{name}.dylib"
        build_stub_dylib(tag, name, inst, assigned[name], p, sys_path)
        link_libs.append(p)
    link_libs.append(sys_path)

    cmd = [LD, ld_mode, "-arch", "arm64e", "-platform_version", "ios", "17.0", "17.0", "-syslibroot", str(STUB_DIR / tag)]
    if install_name:
        cmd += ["-install_name", install_name]
    cmd += [str(o) for o in obj_paths] + [str(l) for l in link_libs] + ["-o", str(out_path)]
    run(cmd)


def build_bundle_metadata() -> dict[str, bytes]:
    info_plist = plistlib.dumps(
        {
            "CFBundleDevelopmentRegion": "en",
            "CFBundleDisplayName": "Cooling Fan",
            "CFBundleExecutable": "RedwoodFanModule",
            "CFBundleIdentifier": "com.redwood.control-center.FanModule",
            "CFBundleInfoDictionaryVersion": "6.0",
            "CFBundleName": "RedwoodFanModule",
            "CFBundlePackageType": "BNDL",
            "CFBundleShortVersionString": "1.0",
            "CFBundleSupportedPlatforms": ["iPhoneOS"],
            "CFBundleVersion": "1",
            "DTPlatformName": "iphoneos",
            "MinimumOSVersion": "17.0",
            "NSPrincipalClass": "RWFanControlCenterModule",
            "UIDeviceFamily": [1, 2],
            "UIRequiredDeviceCapabilities": ["arm64e"],
            "CCUISettingsIconDescriptor": {
                "BackgroundColor": {"SystemColorName": "systemCyanColor"},
                "ModuleImage": {"InternalSymbolName": "fan.fill", "SymbolWeight": "medium"},
            },
        },
        fmt=plistlib.FMT_XML,
    )
    loctable = plistlib.dumps(
        {
            "en": {"CFBundleDisplayName": "Cooling Fan"},
            "zh_CN": {"CFBundleDisplayName": "散热风扇"},
            "zh-Hans": {"CFBundleDisplayName": "散热风扇"},
            "zh_HK": {"CFBundleDisplayName": "散熱風扇"},
            "zh_TW": {"CFBundleDisplayName": "散熱風扇"},
            "LocProvenance": {"en": 1, "zh_CN": 1, "zh-Hans": 1, "zh_HK": 1, "zh_TW": 1},
        },
        fmt=plistlib.FMT_BINARY,
    )
    en_strings = plistlib.dumps({"CFBundleDisplayName": "Cooling Fan"}, fmt=plistlib.FMT_BINARY)
    zh_strings = plistlib.dumps({"CFBundleDisplayName": "散热风扇"}, fmt=plistlib.FMT_BINARY)
    return {
        "Info.plist": info_plist,
        "InfoPlist.loctable": loctable,
        "en.lproj/InfoPlist.strings": en_strings,
        "zh_CN.lproj/InfoPlist.strings": zh_strings,
    }


def main():
    TMP.mkdir(parents=True)
    STUB_DIR.mkdir(parents=True)
    OUT.mkdir(parents=True, exist_ok=True)

    cflags_arm64e = [
        CLANG, "-target", "arm64e-apple-ios17.0", "-isysroot", str(SDK),
        "-Os", "-fPIC", "-Wall", "-Wextra", "-Werror",
        "-D__API_AVAILABLE_PLATFORM_bridgeos(x)=ios,introduced=1.0",
        f"-I{SRC}",
    ]

    # 1. Compile RedwoodFanModule.m -> arm64e MH_BUNDLE
    fan_obj = TMP / "RedwoodFanModule.o"
    run(cflags_arm64e + ["-fobjc-arc", "-fblocks", "-c", str(SRC / "RedwoodFanModule.m"), "-o", str(fan_obj)])
    fan_bin = OUT / "RedwoodFanModule"
    ccui_syms = [
        "_OBJC_CLASS_$_CCUIButtonModuleViewController", "_OBJC_METACLASS_$_CCUIButtonModuleViewController",
        "_OBJC_CLASS_$_CCUIMenuModuleViewController", "_OBJC_METACLASS_$_CCUIMenuModuleViewController",
        "_OBJC_CLASS_$_CCUIMenuModuleItem", "_OBJC_METACLASS_$_CCUIMenuModuleItem",
        "_OBJC_CLASS_$_CCUIStatusUpdate", "_OBJC_METACLASS_$_CCUIStatusUpdate",
        "_OBJC_CLASS_$_CCUIContentModuleContext", "_OBJC_METACLASS_$_CCUIContentModuleContext",
    ]
    link_arm64e_with_stubs(
        "fanmod", [fan_obj], fan_bin, "-bundle", None,
        [
            ("ControlCenterUIKit", "/System/Library/PrivateFrameworks/ControlCenterUIKit.framework/ControlCenterUIKit", [], ccui_syms),
            ("UIKit", "/System/Library/Frameworks/UIKit.framework/UIKit", [SDK / "System/Library/Frameworks/UIKit.framework/UIKit.tbd"], []),
            ("Foundation", "/System/Library/Frameworks/Foundation.framework/Foundation", [SDK / "System/Library/Frameworks/Foundation.framework/Foundation.tbd"], []),
            ("CoreFoundation", "/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation", [SDK / "System/Library/Frameworks/CoreFoundation.framework/CoreFoundation.tbd"], []),
            ("CoreGraphics", "/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", [SDK / "System/Library/Frameworks/CoreGraphics.framework/CoreGraphics.tbd"], []),
            ("libobjc", "/usr/lib/libobjc.A.dylib", [SDK / "usr/lib/libobjc.A.tbd"], []),
            ("libSystem", "/usr/lib/libSystem.B.dylib", [SDK / "usr/lib/libSystem.B.tbd"], ["dyld_stub_binder", "__NSConcreteStackBlock", "__NSConcreteGlobalBlock", "__Block_copy", "__Block_release"]),
        ],
    )

    # 2. Compile RedwoodCCFanSupport.m -> arm64e MH_DYLIB (ZERO PrivateFrameworks!)
    sup_obj = TMP / "RedwoodCCFanSupport.o"
    run(cflags_arm64e + ["-fobjc-arc", "-fblocks", "-c", str(SRC / "RedwoodCCFanSupport.m"), "-o", str(sup_obj)])
    sup_bin = OUT / "RedwoodCCFanSupport.dylib"
    link_arm64e_with_stubs(
        "fansup", [sup_obj], sup_bin, "-dylib", "/var/jb/usr/lib/TweakInject/RedwoodCCFanSupport.dylib",
        [
            ("Foundation", "/System/Library/Frameworks/Foundation.framework/Foundation", [SDK / "System/Library/Frameworks/Foundation.framework/Foundation.tbd"], []),
            ("CoreFoundation", "/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation", [SDK / "System/Library/Frameworks/CoreFoundation.framework/CoreFoundation.tbd"], []),
            ("libobjc", "/usr/lib/libobjc.A.dylib", [SDK / "usr/lib/libobjc.A.tbd"], []),
            ("libSystem", "/usr/lib/libSystem.B.dylib", [SDK / "usr/lib/libSystem.B.tbd"], ["dyld_stub_binder", "__NSConcreteStackBlock", "__NSConcreteGlobalBlock", "__Block_copy", "__Block_release"]),
        ],
    )

    # 3. Compile rw_fanctl.c -> arm64 MH_EXECUTE (ZERO PrivateFrameworks!)
    ld_wrap = TMP / "ld-wrap"
    ld_wrap.mkdir()
    (ld_wrap / "ld").write_text("#!/usr/bin/env bash\nexec /usr/bin/ld64.lld \"$@\"\n")
    os.chmod(ld_wrap / "ld", 0o755)
    fanctl_bin = OUT / "rw-fanctl"
    run([
        CLANG, "-target", "arm64-apple-ios17.0", "-isysroot", str(SDK),
        f"-B{ld_wrap}", "-fuse-ld=lld", "-Os", "-std=c11", "-Wall", "-Wextra", "-Werror",
        "-D__API_AVAILABLE_PLATFORM_bridgeos(x)=ios,introduced=1.0",
        f"-I{SRC}", str(SRC / "rw_fanctl.c"), "-o", str(fanctl_bin),
    ])

    for target in (fan_bin, sup_bin, fanctl_bin):
        run([LDID, "-Cadhoc", "-Hsha256", "-S", str(target)])
        if "LC_CODE_SIGNATURE" not in run([OTOOL, "-l", str(target)], capture=True):
            raise RuntimeError(f"unsigned output: {target.name}")
    # Audits
    print("\n=== AUDITS ===")
    for p, forbid_pf in ((fan_bin, False), (sup_bin, True), (fanctl_bin, True)):
        finfo = run(["file", str(p)], capture=True).strip()
        ot = run([OTOOL, "-L", str(p)], capture=True).strip()
        print(finfo)
        print(ot)
        if forbid_pf and "PrivateFrameworks" in ot:
            sys.exit(f"REDLINE VIOLATION: PrivateFrameworks in {p}")

    # Verify exported ObjC classes in RedwoodFanModule
    nm_out = run([NM, "-gU", str(fan_bin)], capture=True)
    for req in ("_OBJC_CLASS_$_RWFanControlCenterModule", "_OBJC_CLASS_$_RWFanModuleViewController"):
        if req not in nm_out:
            sys.exit(f"Missing symbol {req} in RedwoodFanModule")

    # Pack cc_fan_deploy.tar (extracts cleanly into /var/jb)
    meta = build_bundle_metadata()
    filter_plist = plistlib.dumps({"Filter": {"Bundles": ["com.apple.springboard"]}}, fmt=plistlib.FMT_XML)
    entries = [
        ("Library/ControlCenter/Bundles/RedwoodFanModule.bundle/RedwoodFanModule", 0o755, fan_bin.read_bytes()),
        ("Library/ControlCenter/Bundles/RedwoodFanModule.bundle/Info.plist", 0o644, meta["Info.plist"]),
        ("Library/ControlCenter/Bundles/RedwoodFanModule.bundle/InfoPlist.loctable", 0o644, meta["InfoPlist.loctable"]),
        ("Library/ControlCenter/Bundles/RedwoodFanModule.bundle/en.lproj/InfoPlist.strings", 0o644, meta["en.lproj/InfoPlist.strings"]),
        ("Library/ControlCenter/Bundles/RedwoodFanModule.bundle/zh_CN.lproj/InfoPlist.strings", 0o644, meta["zh_CN.lproj/InfoPlist.strings"]),
        ("usr/lib/TweakInject/RedwoodCCFanSupport.dylib", 0o755, sup_bin.read_bytes()),
        ("usr/lib/TweakInject/RedwoodCCFanSupport.plist", 0o644, filter_plist),
        ("usr/libexec/rw-fanctl", 0o4755, fanctl_bin.read_bytes()),
    ]
    tar_path = OUT / "cc_fan_deploy.tar"
    with tarfile.open(tar_path, "w", format=tarfile.USTAR_FORMAT) as tf:
        for arcname, mode, data in entries:
            ti = tarfile.TarInfo(name=arcname)
            ti.mode = mode
            ti.uid = 0
            ti.gid = 0
            ti.size = len(data)
            tf.addfile(ti, io.BytesIO(data))
    print(f"CC_FAN_BUILT_OK: {tar_path} ({tar_path.stat().st_size} B)")


if __name__ == "__main__":
    main()
