"""Run offline tests from a standalone NX789J source checkout."""
import argparse
from pathlib import Path
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]


def run(name, *args):
    print(f"== {name} ==", flush=True)
    subprocess.run([sys.executable, "-B", name, *args], check=True, cwd=ROOT)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--fan", action="store_true")
    parser.add_argument("--v76", type=Path)
    args = parser.parse_args()
    if not __debug__:
        parser.error("Python assertions are required")
    if args.v76 and not (args.v76 / "userland/init.c").is_file():
        parser.error("expected a v76 source tree")
    run("scripts/release/test_community_audit.py")
    for name in ("redmagic_control", "gamespace", "nx789j_rgb", "nx789j_triggers", "hid", "m2scaler", "w16_power"):
        run(f"scripts/kernel/test_{name}_host.py")
    run("userland/edgeback/test_edgeback_host.py")
    for name in ("w21_power", "w22_gamemode", "w24_sched_wi", "w25_smc_apfs_spi_bt", "gpu_anti_hitch_g8", "gpu_hang_selfheal", "sensors", "event_timing_w79", "iris_enc_ids"):
        run(f"scripts/kernel/test_{name}_host.py")
    run("scripts/release/test_audio_multirate_host.py")
    sys.path.insert(0, str(ROOT / "scripts/kernel"))
    import test_voice_audio_m7_host as audio
    print("Voice audio host gates 1, 2, 4 and 5 only. No firmware or SDK builds.", flush=True)
    audio.check_pure_lf()
    audio.check_static_invariants()
    audio.run_daudio_asan_tests()
    audio.run_plugin_asan_stress_tests()
    if args.fan:
        run("scripts/kernel/test_cc_fan_host.py")
    if args.v76:
        for name in ("audit_kernel_overlays", "test_kernel_overlays", "test_114g_audit", "audit_w21"):
            run(f"scripts/release/{name}.py", "--source-root", args.v76.resolve())
    print("Selected host tests passed. Installation remains BLOCKED.")


if __name__ == "__main__":
    main()
