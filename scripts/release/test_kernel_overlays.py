"""Offline regression checks for pinned source replay and simulated touch input. No device APIs."""
import argparse
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

import audit_kernel_overlays as audit


SOURCE_ROOT = audit.ROOT
PROFILE = json.loads((audit.HERE / "kernel-review.json").read_text())

# poll us, panel dark, contact, latched, history, ms since touch, v76 pair, historical pair.
# Each pair is (sleep duration, scheduling leeway), in microseconds.
CASES = [
    (2000, 0, 0, 1, 1, 2000, (2000, 0), (2000, 0)),
    (2000, 0, 0, 1, 1, 2001, (6000, 0), (2000, 0)),
    (2000, 0, 0, 1, 1, 5000, (6000, 0), (2000, 0)),
    (2000, 0, 0, 1, 1, 5001, (6000, 0), (4000, 0)),
    (2000, 0, 0, 1, 1, 15000, (6000, 0), (4000, 0)),
    (2000, 0, 0, 1, 1, 15001, (12000, 2000), (4000, 0)),
    (2000, 0, 0, 1, 1, 30000, (12000, 2000), (4000, 0)),
    (2000, 0, 0, 1, 1, 30001, (20000, 4000), (6000, 0)),
    (2000, 0, 0, 1, 0, 0, (12000, 2000), (6000, 0)),
    (2000, 0, 0, 0, 1, 30001, (6000, 0), (6000, 0)),
    (2000, 1, 0, 1, 1, 30001, (1000000, 0), (1000000, 0)),
    (2000, 0, 1, 1, 1, 30001, (2000, 0), (2000, 0)),
    (9000, 0, 0, 1, 1, 30001, (20000, 4000), (9000, 0)),
]

HARNESS = r"""
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
/* PURE TIMING FUNCTIONS */
int main(void) {
    unsigned poll, dark, down, latched, history, elapsed;
    while (scanf("%u %u %u %u %u %u", &poll, &dark, &down, &latched, &history, &elapsed) == 6) {
        unsigned sleep_us = nx789j_touch_sleep_w11_us(poll, dark, down, latched, history, elapsed);
        unsigned leeway = nx789j_touch_sleep_leeway_w11_us(sleep_us, dark, down, latched);
        printf("%u %u\n", sleep_us, leeway);
    }
    return 0;
}
"""


def timing(work, source):
    code = HARNESS.replace("/* PURE TIMING FUNCTIONS */", audit.cadence(source).decode())
    subprocess.run(["clang", "-std=c11", "-O1", "-Wall", "-Wextra", "-Werror",
                    "-Wno-unused-parameter", "-fsanitize=address,undefined",
                    "-fno-sanitize-recover=all", "-x", "c", "-", "-o", "timing"],
                   cwd=work, input=code, text=True, check=True)
    inputs = "".join(" ".join(map(str, row[:6])) + "\n" for row in CASES)
    out = subprocess.check_output([str(work / "timing")], input=inputs, cwd=work, text=True)
    return [tuple(map(int, line.split())) for line in out.splitlines()]


class OverlayTest(unittest.TestCase):
    def test_replay_and_timing(self):
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp)
            audit.replay(SOURCE_ROOT, PROFILE, work)
            original = (SOURCE_ROOT / audit.XNU / "added" / audit.TOUCH).read_bytes()
            audit.check(original, PROFILE["files"][audit.TOUCH]["v76"], audit.TOUCH)
            self.assertEqual(timing(work, original), [row[6] for row in CASES])
            self.assertEqual(timing(work, (work / audit.TOUCH).read_bytes()), [row[7] for row in CASES])
            print(f"PASS: {len(CASES)} timing cases per version")

    def test_touch_protocol(self):
        harness = audit.ROOT / "scripts/kernel/test_nx789j_touch_host.c"
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp)
            audit.replay(SOURCE_ROOT, PROFILE, work)
            for historical, root in enumerate((SOURCE_ROOT / audit.XNU / "added", work)):
                with self.subTest(historical=historical):
                    print("Touch protocol:", "historical" if historical else "v76", flush=True)
                    subprocess.run(["clang", "-std=c11", "-O1", "-Wall", "-Wextra", "-Werror",
                                    "-fsanitize=address,undefined", "-fno-sanitize-recover=all",
                                    f"-DREPLAYED_TOUCH={historical}", "-I", root.resolve(),
                                    harness, "-o", "touch"], cwd=work, check=True)
                    subprocess.run([work / "touch"], cwd=work, check=True)

    def test_touch_requires_full_match_even_with_correct_timing(self):
        profile = json.loads(json.dumps(PROFILE))
        profile["files"][audit.TOUCH]["build"] = "0" * 64
        with tempfile.TemporaryDirectory() as tmp:
            with self.assertRaisesRegex(ValueError, "SHA-256 mismatch: " + audit.TOUCH):
                audit.replay(SOURCE_ROOT, profile, Path(tmp))

    def test_changed_delta_rejected_before_apply(self):
        with tempfile.TemporaryDirectory() as tmp:
            profile = dict(PROFILE, delta="0" * 64)
            with self.assertRaisesRegex(ValueError, "review delta"):
                audit.replay(SOURCE_ROOT, profile, Path(tmp))
            self.assertEqual(list(Path(tmp).iterdir()), [])

    def test_drift_in_comparison_rejected(self):
        files = {audit.PREFIX + name: dict(status="different", external_sha256=rec["build"],
                                          git_sha256=rec.get("repo", rec["v76"]))
                 for name, rec in PROFILE["files"].items()}
        comparison = dict(revision=PROFILE["comparison"], files=files)
        audit.verify_comparison(PROFILE, comparison)
        key = audit.PREFIX + "bsd/dev/redwood_net.c"
        files[key]["external_sha256"] = "0" * 64
        with self.assertRaisesRegex(ValueError, "comparison changed"):
            audit.verify_comparison(PROFILE, comparison)
        del files[key]
        with self.assertRaisesRegex(ValueError, "file list changed"):
            audit.verify_comparison(PROFILE, comparison)

    def test_intermediate_wireless_drift_rejected(self):
        profile = json.loads(json.dumps(PROFILE))
        profile["waves"]["w3"]["outputs"][audit.WLAN] = "0" * 64
        with tempfile.TemporaryDirectory() as tmp:
            with self.assertRaisesRegex(ValueError, "SHA-256 mismatch: w3:"):
                audit.replay(SOURCE_ROOT, profile, Path(tmp))

    def test_incomplete_stages_rejected(self):
        for group, item in (("waves", "w2"), ("companions", audit.COMPANIONS[0]),
                            ("files", audit.WLAN)):
            profile = json.loads(json.dumps(PROFILE))
            del profile[group][item]
            with self.subTest(group=group), tempfile.TemporaryDirectory() as tmp:
                with self.assertRaisesRegex(ValueError, "unexpected kernel inventory"):
                    audit.replay(SOURCE_ROOT, profile, Path(tmp))

    def test_modified_source_rejected(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            src = root / audit.XNU / "added" / audit.TARGETS[0]
            src.parent.mkdir(parents=True)
            src.write_bytes(b"changed")
            with self.assertRaisesRegex(ValueError, "SHA-256 mismatch"):
                audit.replay(root, PROFILE, root / "result")
            self.assertFalse((root / "result" / audit.TARGETS[0]).exists())


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--source-root", type=Path, default=audit.ROOT)
    args, remaining = parser.parse_known_args()
    SOURCE_ROOT = args.source_root
    unittest.main(argv=[sys.argv[0], *remaining])
