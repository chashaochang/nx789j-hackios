"""Regression tests for the offline audit. Success means the historical hazard was reproduced."""
import argparse
import json
from pathlib import Path
import struct
import subprocess
import sys
import tempfile
import unittest

import audit_114g as audit


SOURCE_ROOT = audit.ROOT


def image(uuid):
    header = struct.pack("<8I", 0xfeedfacf, 0x100000c, 2, 2, 1, 24, 0, 0)
    return header + struct.pack("<II", 0x1b, 24) + uuid + b"payload"


class AuditTest(unittest.TestCase):
    def test_replay_requires_exact_inputs(self):
        original = b"old\n"
        change = {"line": 1, "before": "old", "after": "new"}
        record = {"base": audit.sha(original), "reference": audit.sha(b"new\n"), "changes": [change]}
        self.assertEqual(audit.replay(original, record), b"new\n")
        with self.assertRaises(ValueError):
            audit.replay(original + b"extra", record)
        for field, value in (("line", 0), ("before", "other"), ("after", "other")):
            with self.subTest(field=field), self.assertRaises(ValueError):
                audit.replay(original, dict(record, changes=[dict(change, **{field: value})]))

    def test_uuid_only(self):
        a, b = image(b"a" * 16), image(b"b" * 16)
        self.assertEqual(audit.compare_images(a, a), "identical")
        self.assertIn("40..55", audit.compare_images(a, b))
        for invalid in (b[:-1], b[:-1] + b"x", b[:36] + bytes(4) + b[40:], b[:32]):
            with self.assertRaises(ValueError):
                audit.compare_images(a, invalid)

    def test_incomplete_or_unexpected_results(self):
        rows = [case + " stop" for case in audit.CASES]
        for invalid in (rows[:-1], rows + rows[:1], rows[:-1] + rows[:1],
                        rows[:-1] + [rows[-1].replace("stop", "unexpected_tool")]):
            with self.assertRaises(ValueError):
                audit.parse_observations("\n".join(invalid))

    def test_missing_sources_are_inconclusive(self):
        with tempfile.TemporaryDirectory() as root:
            result = self.run_probe(root)
            self.assertEqual(result.returncode, 2, result)
            self.assertIn("Audit incomplete", result.stderr)
            self.assertNotIn("BLOCKED", result.stdout)

    @staticmethod
    def run_probe(root):
        return subprocess.run([sys.executable, "-B", audit.__file__, "--source-root", str(root)],
                              capture_output=True, text=True)

    def test_historical_decisions(self):
        base, restored = audit.sources(json.loads(audit.PROFILE.read_text()), SOURCE_ROOT)
        expected = dict.fromkeys(audit.CASES, "format_requested")
        expected.update({"18GiB": "mount", "io_error": "stop"})
        self.assertEqual(audit.simulate(base, "v76", "clang"), expected)
        expected.update({"100GiB": "mount", "101GiB": "mount"})
        self.assertEqual(audit.simulate(restored["userland/init.c"], "114 GiB", "clang"), expected)

    def test_release_is_blocked(self):
        result = self.run_probe(SOURCE_ROOT)
        self.assertEqual(result.returncode, 1, result)
        self.assertIn("BLOCKED: a rejected header", result.stdout)
        self.assertIn("BLOCKED: a 101 GiB header", result.stdout)


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--source-root", type=Path, default=audit.ROOT)
    args, remaining = parser.parse_known_args()
    SOURCE_ROOT = args.source_root
    unittest.main(argv=[sys.argv[0], *remaining])
