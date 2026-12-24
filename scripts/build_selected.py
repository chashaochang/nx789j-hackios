"""Build selected user-space components offline. Never install, deploy or flash."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]
CLT = Path("/opt/unixnu-linux/CommandLineTools/usr/bin")
BUILDERS = {
    "sensors_bridge_t114": ["libredwood26_sensors.dylib"],
    "settings_fix_t113": ["libredwood26_settings.dylib"],
    "cc_fan_module": ["RedwoodFanModule", "RedwoodCCFanSupport.dylib", "rw-fanctl"],
    "cc_rgb_loh": ["RedwoodRGBModule", "RedwoodCCRGBSupport.dylib", "rw-rgb"],
    "display_align_loh": ["RedwoodDisplayAlign.dylib", "rw-patch-mg-screenclass"],
    "edgeback_loh": ["RedwoodEdgeBack.dylib", "RedwoodEdgeBackApp.dylib", "rw-edgebackctl"],
    "redmagic_control_loh": ["RedMagicControl", "rw-gamectl"],
}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("destination", type=Path, help="new directory")
    parser.add_argument("--assets", type=Path, help="include RedMagicControl with eight supplied PNGs")
    args = parser.parse_args()
    if not __debug__:
        parser.error("Python assertions are required")
    sdk, ldid = (os.getenv("NX789J_" + key) for key in ("SDK", "LDID"))
    if not sdk or not Path(sdk).is_dir() or not ldid or not Path(ldid).is_file():
        parser.error("set NX789J_SDK to the SDK directory and NX789J_LDID to the signing executable")
    for tool in (CLT / "ld", CLT / "nm", CLT / "otool", Path("/opt/unixnu-linux/llvm/bin/clang"),
                 Path("/usr/bin/ld64.lld"), Path(ldid)):
        if not os.access(tool, os.X_OK):
            parser.error(f"missing executable: {tool}")
    if not shutil.which("file"):
        parser.error("missing file utility")
    env = dict(os.environ, NX789J_SDK=str(Path(sdk).resolve()), NX789J_LDID=str(Path(ldid).resolve()))
    if args.assets:
        env["NX789J_ASSETS"] = str(args.assets.resolve(strict=True))
    output = args.destination.absolute()
    output.mkdir(parents=True)
    report = {}
    for name, targets in BUILDERS.items():
        if name == "redmagic_control_loh" and not args.assets:
            print("SKIP RedMagicControl: supply --assets for the app and game controller")
            continue
        dest = output / name
        dest.mkdir()
        env["NX789J_OUT"] = str(dest)
        cmd = [sys.executable, "-B", ROOT / f"scripts/userland/build_{name}.py"]
        if name in ("sensors_bridge_t114", "settings_fix_t113"):
            cmd += ["--out-dylib", dest / targets[0], "--sdk", env["NX789J_SDK"], "--ldid", env["NX789J_LDID"]]
        elif name in ("display_align_loh", "edgeback_loh"):
            cmd += ["--out", dest]
        subprocess.run(cmd, cwd=ROOT, env=env, check=True)
        for target in targets:
            path = dest / target
            commands = subprocess.check_output([CLT / "otool", "-l", path], text=True)
            deps = subprocess.check_output([CLT / "otool", "-L", path], text=True)
            slices = 2 if target == "RedwoodEdgeBackApp.dylib" else 1
            if commands.count("LC_CODE_SIGNATURE") != slices:
                raise ValueError(f"missing or unexpected signature commands: {target}")
            private = [line.strip().split()[0] for line in deps.splitlines() if "PrivateFrameworks" in line]
            if private and (target not in {"RedwoodRGBModule", "RedwoodFanModule"} or
                            private != ["/System/Library/PrivateFrameworks/ControlCenterUIKit.framework/ControlCenterUIKit"]):
                raise ValueError(f"unexpected dependency in {target}: {private}")
            report[target] = {"sha256": hashlib.sha256(path.read_bytes()).hexdigest(),
                              "signature_commands": slices, "private_frameworks": private}
    (output / "build-check.json").write_text(json.dumps(report, indent=2) + "\n")
    print(f"Verified {len(report)} Mach-O files. No deployment performed.")


if __name__ == "__main__":
    main()
