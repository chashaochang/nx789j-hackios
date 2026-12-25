#!/usr/bin/env python3
"""Host ASan+UBSan+Werror tests for w24_sched_wi (K90 C5 + C4)."""
from __future__ import annotations

import re
import subprocess
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
HEADER = ROOT / "patches/xnu-12377/added/osfmk/kern/sched_clutch_interactivity.h"
PATCH = ROOT / "patches/xnu-12377/w24-sched-clutch-wi-persona.patch"


def extract_added_block(patch_txt: str, start_marker: str, end_marker: str) -> str:
    start = patch_txt.index(start_marker)
    end = patch_txt.index(end_marker, start)
    lines = [
        line[1:]
        for line in patch_txt[start:end].splitlines()
        if line.startswith(("+", " ")) and not line.startswith("+++ ")
    ]
    return "\n".join(lines)


def main() -> int:
    hdr_bytes = HEADER.read_bytes()
    assert b"\r" not in hdr_bytes, "CR byte in sched_clutch_interactivity.h"
    hdr_txt = hdr_bytes.decode("utf-8")
    assert not re.search(r"\b(float|double)\b", hdr_txt), "FP type in kernel header!"
    assert "__uint128_t" not in hdr_txt and "udivti3" not in hdr_txt

    patch_bytes = PATCH.read_bytes()
    assert b"\r" not in patch_bytes, "CR byte in w24 patch"
    patch_txt = patch_bytes.decode("utf-8")
    assert "annibale_perfctl_work_interval" not in patch_txt, "Foreign annibale symbol leaked into w24 patch!"
    assert "#define PERSONA_OP_PIDINFO_AUDIT_TOKEN 10" in patch_txt
    assert "#define WORK_INTERVAL_OPERATION_START   0x00000006" in patch_txt
    assert "#define WORK_INTERVAL_OPERATION_UPDATE  0x00000007" in patch_txt
    assert "#define WORK_INTERVAL_OPERATION_FINISH  0x00000008" in patch_txt

    floor_fn = extract_added_block(
        patch_txt,
        "+static inline uint8_t\n+sched_clutch_ui_critical_interactivity_floor(",
        "\n \n /*",
    )
    wi_params = extract_added_block(
        patch_txt,
        "+struct work_interval_instance_params {",
        "\n+};\n",
    ) + "\n};"

    harness = f"""
#include <assert.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>

#include "{HEADER}"

#define THREAD_GROUP_FLAGS_CRITICAL (1u << 2)
typedef enum {{
    TH_BUCKET_FIXPRI = 0,
    TH_BUCKET_SHARE_FG = 1,
    TH_BUCKET_SHARE_IN = 2,
    TH_BUCKET_SHARE_DF = 3,
    TH_BUCKET_SHARE_UT = 4,
    TH_BUCKET_SHARE_BG = 5,
}} sched_bucket_t;
static uint8_t sched_clutch_bucket_group_interactive_pri = 10;

{floor_fn}

{wi_params}

_Static_assert(sizeof(struct work_interval_instance_params) == 0x38, "wiip size must be 0x38 (56 B)");
_Static_assert(offsetof(struct work_interval_instance_params, wiip_instance_id) == 8, "wiip_instance_id offset 8");
_Static_assert(offsetof(struct work_interval_instance_params, wiip_create_flags) == 0x30, "wiip_create_flags offset 0x30");

int main(void) {{
    const uint8_t pri = 10;
    const uint64_t min_window = 1000000ULL;

    /* 1. Regression: blocked == 0 must not divide by zero or collapse to (0, 0). */
    uint64_t used = 5000000ULL, blocked = 0;
    sched_clutch_cpu_pending_adjust(&used, &blocked, 1, pri, 0, min_window);
    assert(used + blocked == 5000000ULL);
    assert(sched_clutch_score_from_pair(used, blocked, pri, 0) == 1);

    /* Step by 1 point across the entire [0, 2*pri] score range. */
    for (uint8_t step = 2; step <= 2 * pri; step++) {{
        sched_clutch_cpu_pending_adjust(&used, &blocked, 1, pri, 0, min_window);
        assert(sched_clutch_score_from_pair(used, blocked, pri, 0) == step);
    }}
    assert(used == 0 && blocked == 5000000ULL);

    /* 2. Zero-history pair uses min_window and advances from previous score. */
    used = 0; blocked = 0;
    sched_clutch_cpu_pending_adjust(&used, &blocked, 3, pri, 4, min_window);
    assert(used + blocked == min_window);
    assert(sched_clutch_score_from_pair(used, blocked, pri, 4) == 7);

    /* 3. Saturation: 256+ pending intervals must not wrap uint8_t to 0. */
    assert(sched_clutch_pending_intervals(256ULL * 1000ULL, 1000ULL) == UINT8_MAX);
    assert(sched_clutch_pending_intervals(1000000ULL * 1000ULL, 1000ULL) == UINT8_MAX);
    assert(sched_clutch_pending_intervals(999ULL, 1000ULL) == 0);
    assert(sched_clutch_pending_intervals(1000ULL, 0ULL) == 0);

    /* 4. Large uint64 values must not overflow score computation. */
    uint64_t big_u = UINT64_MAX - 100ULL, big_b = UINT64_MAX - 100ULL;
    assert(sched_clutch_score_from_pair(big_u, big_b, pri, 0) == pri);
    sched_clutch_cpu_pending_adjust(&big_u, &big_b, 5, pri, 0, min_window);
    assert(sched_clutch_score_from_pair(big_u, big_b, pri, 0) == pri + 5);

    /* 5. UI critical interactivity floor: FG/IN -> 2*pri, DF -> pri, UT/BG unchanged. */
    assert(sched_clutch_ui_critical_interactivity_floor(THREAD_GROUP_FLAGS_CRITICAL, TH_BUCKET_SHARE_FG, 0) == 20);
    assert(sched_clutch_ui_critical_interactivity_floor(THREAD_GROUP_FLAGS_CRITICAL, TH_BUCKET_SHARE_IN, 5) == 20);
    assert(sched_clutch_ui_critical_interactivity_floor(THREAD_GROUP_FLAGS_CRITICAL, TH_BUCKET_SHARE_DF, 2) == 10);
    assert(sched_clutch_ui_critical_interactivity_floor(THREAD_GROUP_FLAGS_CRITICAL, TH_BUCKET_SHARE_DF, 15) == 15);
    assert(sched_clutch_ui_critical_interactivity_floor(THREAD_GROUP_FLAGS_CRITICAL, TH_BUCKET_SHARE_UT, 0) == 0);
    assert(sched_clutch_ui_critical_interactivity_floor(THREAD_GROUP_FLAGS_CRITICAL, TH_BUCKET_SHARE_BG, 0) == 0);
    assert(sched_clutch_ui_critical_interactivity_floor(0, TH_BUCKET_SHARE_FG, 3) == 3);

    puts("PASS: w24 sched_clutch interactivity, UI critical floor, and WI/persona ABI tests passed");
    return 0;
}}
"""
    with tempfile.TemporaryDirectory(prefix="test-w24-sched-wi-") as td:
        src = Path(td) / "test.c"
        exe = Path(td) / "test"
        src.write_text(harness, encoding="utf-8")
        subprocess.run([
            "clang", "-std=gnu11", "-O1", "-Wall", "-Wextra", "-Werror",
            "-fsanitize=address,undefined", "-fno-sanitize-recover=all",
            str(src), "-o", str(exe),
        ], check=True)
        subprocess.run([str(exe)], check=True)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
