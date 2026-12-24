#!/usr/bin/env python3
"""Replay selected historical added/ overlays in a temporary directory. Never build an XNU kernel."""
import argparse
import hashlib
import json
from pathlib import Path
import subprocess
import sys
import tempfile

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
XNU = Path("patches/xnu-12377")
PREFIX = f"{XNU}/added/"
TOUCH = "bsd/dev/hakios_nx789j_touch.c"
MODEM = "bsd/dev/hakios_nx789j_modem.c"
HOOKS = {
    "bsd/sys/redwood_input.h": "periph-t111-hooks.patch",
    "iokit/Kernel/MiniAppleARMBacklight.cpp": "sensors-hook-t111.patch",
    "iokit/Kernel/GenericARMPE.cpp": "hid-resource-t117.patch",
    "iokit/Kernel/MiniDrivers.h": "hid-resource-t117.patch",
}
USB_MUX = ("bsd/dev/redwood_usb_data.c", "iokit/Kernel/RedwoodBT.cpp",
           "pexpert/pexpert/qcom_usb_debug.h")
WLAN = "bsd/dev/hakios_dada_wlan.c"
APPLE = "bsd/dev/redwood_apple80211.c"
WLAN_CPP = "iokit/Kernel/RedwoodWLAN.cpp"
WAVES = {
    "w1": (WLAN, "bsd/dev/redwood_bt.c", "bsd/dev/redwood_usb_drd.c"),
    "w2": ("iokit/Kernel/MiniAppleCredentialManagerCore.h",),
    "w3": (WLAN, APPLE, WLAN_CPP, "bsd/dev/redwood_sta.c", "bsd/sys/redwood_sta.h"),
    "w4": (WLAN, APPLE, WLAN_CPP, "bsd/dev/redwood_net.c", "bsd/sys/redwood_net.h"),
}
COMPANIONS = ("bsd/sys/redwood_ap.h", "iokit/Kernel/RedwoodUSBMux.cpp")
TARGETS = [*HOOKS, MODEM, TOUCH, *USB_MUX, *sorted(set().union(*WAVES.values()))]


def digest(data):
    return hashlib.sha256(data).hexdigest()


def check(data, expected, label):
    if digest(data) != expected:
        raise ValueError(f"SHA-256 mismatch: {label}")
    return data


def read(root, name):
    path = root / name
    if path.is_symlink() or not path.is_file() or not path.resolve().is_relative_to(root):
        raise ValueError(f"expected regular input under source root: {name}")
    return path.read_bytes()


def verify_comparison(profile, comparison):
    if comparison["revision"] != profile["comparison"]:
        raise ValueError("wrong comparison revision")
    storage = {"bsd/dev/redwood_ufs.c", "bsd/dev/redwood_ufshc.c", "bsd/dev/redwood_ufshc.h"}
    changed = {name[len(PREFIX):]: info for name, info in comparison["files"].items()
               if name.startswith(PREFIX) and info["status"] == "different"}
    if set(changed) - storage != set(profile["files"]):
        raise ValueError("non-storage file list changed")
    for name, record in profile["files"].items():
        item = changed[name]
        if (item["git_sha256"] != record.get("repo", record["v76"])
                or item["external_sha256"] != record["build"]):
            raise ValueError(f"comparison changed: {name}")


def apply(work, name, patch, zero_context=False):
    # Only use zero-context hunks on a byte-for-byte pinned source. Check the result too.
    cmd = ["git", "apply", "--no-index", "--include=" + name]
    if zero_context:
        cmd.append("--unidiff-zero")
    subprocess.run([*cmd, "-"], input=patch, cwd=work, check=True)


def cadence(source):
    start = source.index(b"static inline uint32_t\nnx789j_touch_sleep_us(")
    end = source.index(b"/* ---- End pure v58-w11 deep bright-idle touch cadence", start)
    return source[start:end]


def replay(root, profile, work):
    root = root.resolve(strict=True)
    hooks = {name: record["overlay"] for name, record in profile["files"].items() if "overlay" in record}
    if hooks != HOOKS or set(profile["patches"]) != set(HOOKS.values()):
        raise ValueError("unexpected overlay list")
    delta = check((HERE / "kernel-review.patch").read_bytes(), profile["delta"], "review delta")
    if (set(profile["files"]) != set(TARGETS) or set(profile["waves"]) != set(WAVES)
            or set(profile["companions"]) != set(COMPANIONS)):
        raise ValueError("unexpected kernel inventory")
    patches = {}
    for label, targets in WAVES.items():
        stage = profile["waves"][label]
        if set(stage["outputs"]) != set(targets):
            raise ValueError(f"unexpected {label} outputs")
        patches[label] = check(read(HERE, f"kernel-{label}.patch"), stage["sha256"], label)
    for name in COMPANIONS:
        data = check(read(HERE, Path("kernel-inputs") / name), profile["companions"][name], name)
        (work / name).parent.mkdir(parents=True, exist_ok=True)
        (work / name).write_bytes(data)
    for name in TARGETS:
        record = profile["files"][name]
        data = read(root, XNU / "added" / name)
        dest = work / name
        # Two files have a community edit prior to applying the standard v76 hooks.
        already_edited = "repo" in record and digest(data) == record["repo"]
        if not already_edited:
            check(data, record["v76"], name)
        dest.parent.mkdir(parents=True, exist_ok=True)
        dest.write_bytes(data)
        if not already_edited and ("repo" in record or name in (MODEM, TOUCH, *USB_MUX)):
            apply(work, name, delta, zero_context=True)
        if "repo" in record:
            check(dest.read_bytes(), record["repo"], name)
        if name in HOOKS:
            hook = HOOKS[name]
            patch = check(read(root, XNU / hook), profile["patches"][hook], hook)
            apply(work, name, patch)
        for label, targets in WAVES.items():
            if name in targets:
                apply(work, name, patches[label], zero_context=True)
                check(dest.read_bytes(), profile["waves"][label]["outputs"][name], f"{label}: {name}")
        result = dest.read_bytes()
        check(result, record["build"], name)
        if name == TOUCH:
            check(cadence(result), record["cadence"], "touch cadence")
        print("MATCH", name)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--source-root", type=Path, default=ROOT, help="v76 or reviewed community checkout")
    parser.add_argument("--comparison", type=Path, help="optional compare_build_sources.py report for e9d1b61")
    args = parser.parse_args()
    profile = json.loads((HERE / "kernel-review.json").read_text())
    if args.comparison:
        verify_comparison(profile, json.loads(args.comparison.read_text()))
        print("Comparison confirmed for all non-storage differences")
    with tempfile.TemporaryDirectory(prefix="nx789j-overlays-") as tmp:
        replay(args.source_root, profile, Path(tmp))
    print(f"Reviewed subset: {len(TARGETS)} full matches, {len(COMPANIONS)} companion files")
    print("No kernel build, device test or release approval.")


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, TypeError, KeyError, subprocess.CalledProcessError) as error:
        print(f"Audit incomplete: {error}", file=sys.stderr)
        raise SystemExit(2)
