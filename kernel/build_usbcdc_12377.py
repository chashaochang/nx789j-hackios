#!/usr/bin/env python3
"""Compile NX789J SM8750 usbcdc sources against xnu-12377 (arm64e) into libNx789jUsbCdc.a and audit."""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import shutil
import struct
import subprocess
from pathlib import Path


def sha256_path(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        while chunk := f.read(1 << 20):
            h.update(chunk)
    return h.hexdigest()


def build_c_cmd(cpo_path: Path, xnu: Path, src: Path, obj: Path, includes: list[Path]) -> tuple[list[str], str]:
    raw_cpo = cpo_path.read_text(encoding="utf-8")
    cpo = json.loads(raw_cpo[: raw_cpo.find("}") + 1])
    orig_args = cpo["arguments"]
    cxx_only = (
        "-fapple-kext", "-fno-rtti", "-fno-exceptions", "-fno-threadsafe-statics",
        "-fcxx-modules", "-fvisibility-inlines-hidden", "-fsized-deallocation",
        "-fno-c++-static-destructors", "-fc++-static-destructors=none",
    )
    cmd = [orig_args[0]]
    skip_next = False
    for i, arg in enumerate(orig_args):
        if skip_next:
            skip_next = False
            continue
        if i == 0:
            continue
        if arg in ("-xc", "-xc++", "-w"):
            continue
        if arg in ("-x", "-o"):
            skip_next = True
            continue
        if arg == "-Xclang" and i + 1 < len(orig_args) and orig_args[i + 1].startswith("-W") and not orig_args[i + 1].startswith("-Wno-"):
            skip_next = True
            continue
        if (arg.startswith("-W") and not arg.startswith("-Wno-")) or arg == cpo["file"] or arg == cpo["output"] or arg.startswith("-fsanitize"):
            continue
        if arg in cxx_only or arg.startswith(("-std=", "-stdlib=", "--driver-mode=", "--ld-path=")):
            continue
        cmd.append(arg)
    cmd[1:1] = ["--driver-mode=gcc", "-x", "c", "-std=gnu11", "-ffreestanding"]
    for inc in includes:
        cmd.extend(["-I", str(inc)])
    cmd.extend(["-I", str(xnu / "osfmk")])
    cmd.extend([
        '-DQUD_SOC_HEADER="soc/Sm8750.h"',
        "-DXNU_QCOM_USB_DEBUG=1",
        "-DQUD_LOADER_RETURN_REBOOT=1",
        "-mgeneral-regs-only",
        "-Wall", "-Wextra", "-Werror",
        "-Wno-unused-parameter",
        "-Wno-missing-include-dirs",
        "-Wno-missing-field-initializers",
        "-Wno-missing-designated-field-initializers",
        str(src), "-o", str(obj),
    ])
    return cmd, cpo["directory"]


def audit_macho(object_path: Path, objdump_bin: str, nm_bin: str, env: dict[str, str]) -> dict[str, int]:
    data = object_path.read_bytes()
    magic, cpu, subtype, kind, count, _ = struct.unpack_from("<6I", data)
    if (magic, cpu, subtype, kind) != (0xfeedfacf, 0x100000c, 0x80000002, 1):
        raise SystemExit(
            f"Unexpected Mach-O object header in {object_path.name}: "
            f"magic={magic:#x} cpu={cpu:#x} subtype={subtype} kind={kind}"
        )
    offset = 32
    deployment = None
    for _ in range(count):
        cmd, length = struct.unpack_from("<II", data, offset)
        if cmd == 0x32:
            deployment = struct.unpack_from("<II", data, offset + 8)
        offset += length
    if deployment != (2, 0x1a0000):
        raise SystemExit(f"Unexpected iOS deployment version {deployment} in {object_path.name}")

    asm = subprocess.check_output([objdump_bin, "-d", str(object_path)], env=env, text=True)
    insns = sum(1 for line in asm.splitlines() if "\t" in line and re.match(r"^\s*[0-9a-f]+:\s+[0-9a-f]+\s+\t[a-z]", line))
    fp_hits = [
        line for line in asm.splitlines()
        if re.search(r"\t(?:fadd|fsub|fmul|fdiv|scvtf|ucvtf|fcvtz|fmadd|fmsub|fcmp)\b", line)
    ]
    nms = subprocess.check_output([nm_bin, str(object_path)], env=env, text=True)
    ud_hits = [line for line in nms.splitlines() if "__udivti3" in line]
    if insns <= 0 or fp_hits or ud_hits:
        raise SystemExit(
            f"Audit failed on {object_path.name}: insns={insns} FP_ARITH={len(fp_hits)} udivti3={len(ud_hits)}"
        )
    return {"insns": insns, "fp": len(fp_hits), "udivti3": len(ud_hits)}


def parse_args() -> argparse.Namespace:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--xnu", type=Path, default=Path(os.environ["NX789J_XNU"]) if os.environ.get("NX789J_XNU") else None)
    ap.add_argument("--src", type=Path, default=Path(os.environ["NX789J_USBCDC_SRC"]) if os.environ.get("NX789J_USBCDC_SRC") else None)
    ap.add_argument("--sdk", type=Path, default=Path(os.environ["NX789J_SDK"]) if os.environ.get("NX789J_SDK") else None)
    ap.add_argument("--out", type=Path, default=Path(os.environ.get("NX789J_OUT", "./out/usbcdc")))
    ap.add_argument("--platform-path", type=Path, default=Path(os.environ["UNIXNU_PLATFORM_PATH"]) if os.environ.get("UNIXNU_PLATFORM_PATH") else None)
    ap.add_argument("--unixnu-root", type=Path, default=Path(os.environ.get("UNIXNU_LINUX_ROOT", "/opt/unixnu-linux")))
    ap.add_argument("--compile-record", type=Path, default=None, help="Path to startup.o.json inside XNU build dir")
    return ap.parse_args()


def main() -> int:
    args = parse_args()
    if args.xnu is None or args.src is None or args.sdk is None:
        raise SystemExit("ERROR: Provide --xnu, --src, and --sdk (or set NX789J_XNU, NX789J_USBCDC_SRC, NX789J_SDK).")

    xnu = args.xnu.resolve()
    mod = args.src.resolve()
    sdk = args.sdk.resolve()
    out_dir = args.out.resolve()
    platform_path = (args.platform_path or (sdk.parent / "Platforms/iPhoneOS.platform")).resolve()
    c_record = (args.compile_record or (xnu / "BUILD/obj/DEVELOPMENT_ARM64_BCM2837/osfmk/DEVELOPMENT/startup.o.json")).resolve()

    if not c_record.is_file():
        raise SystemExit(f"Missing osfmk compile record: {c_record}")
    out_dir.mkdir(parents=True, exist_ok=True)

    env = os.environ.copy()
    env["PATH"] = (
        f"{args.unixnu_root / 'CommandLineTools/usr/bin'}:{args.unixnu_root / 'bin'}:"
        + env.get("PATH", "")
    )
    env["UNIXNU_SDKROOT"] = str(sdk)
    env["UNIXNU_SDK_VERSION"] = "26.0"
    env["UNIXNU_PLATFORM_PATH"] = str(platform_path)
    env["PLATFORM"] = "iPhoneOS"
    env["LC_ALL"] = "C"

    sources = [
        mod / "soc/QcomUsbPrepare.c",
        mod / "soc/QcomUsbQualify.c",
        mod / "soc/QcomUsbBypass.c",
        mod / "soc/QcomUsbDmaDomain.c",
        mod / "soc/QcomSm8750Phy.c",
        mod / "usb/Dwc3.c",
        mod / "usb/UsbHostClass.c",
        mod / "kernel/QcomXnuUsbDebug.c",
        mod / "kernel/QcomUsbScreenshot.c",
    ]
    includes = [mod, mod / "include", mod / "soc", mod / "usb", mod / "kernel"]
    for req in sources:
        if not req.is_file():
            raise SystemExit(f"Missing source: {req}")

    ar_bin = next((shutil.which(n, path=env["PATH"]) for n in ("llvm-ar", "llvm-ar-18", "ar") if shutil.which(n, path=env["PATH"])), "ar")
    nm_bin = next((shutil.which(n, path=env["PATH"]) for n in ("llvm-nm", "llvm-nm-18", "nm") if shutil.which(n, path=env["PATH"])), "nm")
    objdump_bin = shutil.which("llvm-objdump", path=env["PATH"]) or shutil.which("llvm-objdump") or "llvm-objdump"

    objs = []
    source_sha = {}
    for src in sources:
        obj = out_dir / (src.stem + ".o")
        cmd, cwd = build_c_cmd(c_record, xnu, src, obj, includes)
        subprocess.run(cmd, cwd=cwd, env=env, check=True)
        st = audit_macho(obj, objdump_bin, nm_bin, env)
        print(f"  {obj.name}: insns={st['insns']} FP_ARITH={st['fp']} udivti3={st['udivti3']}")
        objs.append(obj)
        source_sha[src.name] = sha256_path(src)

    archive = out_dir / "libNx789jUsbCdc.a"
    archive.unlink(missing_ok=True)
    subprocess.run([ar_bin, "rcs", str(archive), *(str(o) for o in objs)], env=env, check=True)

    defined = subprocess.check_output([nm_bin, "--defined-only", str(archive)], env=env, text=True)
    req_syms = (
        "_qcom_usb_debug_init", "_qcom_usb_debug_boot_cpu", "_qcom_usb_debug_write",
        "_qcom_usb_debug_putc", "_qcom_usb_debug_poll", "_qcom_usb_debug_poll_active",
        "_qcom_usb_debug_control_start", "_qcom_usb_debug_panic_drain",
        "_qcom_usb_debug_register_framebuffer", "_qcom_usb_debug_get_status",
        "_qcom_usb_debug_wait_drained", "_qcom_usb_debug_stop",
        "_qcom_usb_debug_suspend_for_host", "_qcom_usb_debug_resume_device",
        "_qcom_usb_debug_is_suspended", "_qcom_usb_mtp_read", "_qcom_usb_mtp_write",
        "_qcom_usb_mux_set_callbacks", "_qcom_usb_mux_read", "_qcom_usb_mux_write",
        "_qcom_usb_mux_rx_pending", "_qcom_usb_mux_tx_free", "_qcom_usb_mux_tx_pending",
        "_qcom_usb_mux_tx_idle", "_qcom_usb_mux_enabled", "_qcom_usb_mux_active",
        "_qcom_usb_mux_max_packet", "_qcom_usb_mux_generation", "_qcom_usb_mux_flush",
        "_qcom_usb_mux_request_zlp", "_qcom_usb_mux_get_stats", "_qcom_usb_get_mode",
        "_qcom_usb_set_apple_serial", "_qcom_usb_mode_switch_begin",
        "_qcom_usb_mode_switch_finish", "_dwc3_apple_mode", "_dwc3_mux_get_stats",
        "_qusb_hc_init", "_qusb_hc_set_role", "_qusb_hc_bind_config",
        "_qusb_uac2_set_sample_rate", "_qusb_uac2_pacer_next_samples",
        "_qusb_hid_decode_gamepad", "_qusb_msc_probe", "_qusb_msc_read_blocks",
    )
    for req_sym in req_syms:
        if req_sym not in defined:
            raise SystemExit(f"Missing symbol {req_sym} in {archive}")

    arch_sha = sha256_path(archive)
    (out_dir / "build-report.json").write_text(
        json.dumps({
            "archive": str(archive),
            "archive_sha256": arch_sha,
            "objects": [o.name for o in objs],
            "source_sha256": source_sha,
        }, indent=2) + "\n",
        encoding="utf-8",
    )
    print(f"USBCDC_ARCHIVE_READY sha256={arch_sha} members={len(objs)}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
