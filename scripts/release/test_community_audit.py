"""Local regression tests. All identifiers are synthetic."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

AUDIT = Path(__file__).with_name("audit_opensource_safety.py")


class AuditTest(unittest.TestCase):
    def scan(self, files, *, link=False):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            for name, data in files.items():
                (root / name).write_bytes(data)
            if link:
                (root / "linked").symlink_to(root / "missing")
            result = subprocess.run(
                [sys.executable, "-B", str(AUDIT), "--root", tmp, "--strict-personal", "--json"],
                capture_output=True, text=True, env=dict(os.environ, NX789J_PRIVATE_MARKERS="sample-local-value"),
            )
            report = json.loads(result.stdout)
            self.assertEqual(result.returncode, int(bool(report["violations"])))
            self.assertNotIn("sample-local-value", result.stdout)
            return report

    def test_sensitive_inputs(self):
        serial = b"F" + b"Y" + b"0" * 7 + b"ABC"
        result = self.scan({
            "serial.inc": serial,
            "split.py": b'"' + serial[:2] + b'" + "' + serial[2:] + b'"',
            "config": b"sample-local-value",
            "archive.zip": b"content",
            "private.yaml": b"-----BEGIN " + b"OPENSSH PRIVATE KEY-----",
            "large.txt": b" " * (4 * 1024 * 1024) + serial,
        }, link=True)
        self.assertCountEqual([v["kind"] for v in result["violations"]],
                              ["personal_serial"] * 3 + ["private_marker", "forbidden_blob", "private_key", "invalid_path"])

    def test_diagnostics(self):
        report = self.scan({"images": b"icon@3x.png", "notes": b"sample" + b"@example.org",
                            "binary": bytes([0, 1]), "local": b"/storage/" + b"Users/example/path"})
        self.assertEqual(report["violations_count"], 0)
        self.assertCountEqual([w["kind"] for w in report["warnings"]], ["email", "binary_review", "local_path"])


if __name__ == "__main__":
    unittest.main()
