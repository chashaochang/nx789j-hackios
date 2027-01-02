#!/usr/bin/env python3
"""Host static-invariant test for canonical Apple Iris VideoToolbox encoder IDs."""
from __future__ import annotations

from pathlib import Path
import re

REPO = Path(__file__).resolve().parents[2]
ENC_SRC = REPO / "userland/iris_vt_encoder.c"


def main() -> int:
    raw = ENC_SRC.read_bytes()
    assert b"\r" not in raw, f"CR byte found in {ENC_SRC}"
    txt = raw.decode("utf-8")

    expected_macros = {
        "IRIS_VT_ENC_ID_H264_CANONICAL": 'CFSTR("com.apple.videotoolbox.videoencoder.h264")',
        "IRIS_VT_ENC_ID_HEVC_CANONICAL": 'CFSTR("com.apple.videotoolbox.videoencoder.hevc")',
        "IRIS_VT_ENC_ID_H264_LEGACY": 'CFSTR("com.redwood.videotoolbox.videoencoder.iris.avc")',
        "IRIS_VT_ENC_ID_HEVC_LEGACY": 'CFSTR("com.redwood.videotoolbox.videoencoder.iris.hevc")',
    }
    for name, val in expected_macros.items():
        pat = rf"#define\s+{re.escape(name)}\s+{re.escape(val)}"
        assert re.search(pat, txt), f"missing or mismatched macro {name}"

    assert "IRIS_VT_ENC_ID_HEVC_CANONICAL : IRIS_VT_ENC_ID_H264_CANONICAL" in txt
    assert "if (!CFEqual(req_id, canon_id) && !CFEqual(req_id, legacy_id))" in txt
    assert txt.count("IRIS_VT_ENC_ID_HEVC_CANONICAL") >= 5
    assert txt.count("IRIS_VT_ENC_ID_H264_CANONICAL") >= 5
    assert "PrivateFrameworks" not in txt, "unexpected PrivateFrameworks reference"
    print("IRIS_ENC_IDS_HOST_TEST_PASS")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
