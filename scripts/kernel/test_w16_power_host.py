#!/usr/bin/env python3
"""Host ASan+UBSan & gcc -Werror unit tests for NX789J w16_power kernel helpers."""
from __future__ import annotations

import os
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
ADSP_C = REPO / "patches/xnu-12377/added/bsd/dev/redwood_adsp.c"
DAUDIO_C = REPO / "patches/xnu-12377/added/bsd/dev/hakios_dada_audio.c"
WIFI_C = REPO / "patches/xnu-12377/added/bsd/dev/hakios_dada_wifi.c"

HARNESS_C = r"""
#include <assert.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>

extern bool redwood_adsp_gpr_is_stream_tx_w16(uint32_t gpr_op);
extern bool redwood_adsp_gpr_is_stream_rx_w16(uint32_t gpr_op);
extern uint32_t redwood_adsp_link_wait_us(unsigned idle_loops, bool dark, uint32_t sync_waiters, bool only_play_done);
extern uint32_t redwood_adsp_link_wait_us_w21(uint32_t v26_us, unsigned idle_loops, bool dark,
    uint32_t sync_waiters, bool only_play_done);
extern uint32_t redwood_adsp_link_wait_us_w16(uint32_t w21_us, unsigned idle_loops, bool dark,
    uint32_t sync_waiters, bool only_stream_done, bool w16_en);
extern uint32_t redwood_adsp_link_dark_leeway_us_w16(uint32_t base_leeway_us, uint32_t wait_us,
    bool dark, bool coalesce, bool only_stream_done, bool w16_en);

extern bool hakios_dada_feeder_can_park_w16(bool idle_en, bool panel_off, bool amps_on,
    uint32_t vmode, uint32_t ring_avail, uint32_t mic_wants,
    bool aec_active, bool depop_busy, uint32_t silent_periods,
    uint64_t now_ticks, uint64_t last_activity_ticks,
    uint64_t min_quiet_ticks, uint64_t bright_quiet_ticks,
    bool local_amp_allowed);

extern uint32_t w16_wifi_idle_sleep_us(uint32_t w12_us, bool poll_custom, uint32_t stage, bool dark, uint32_t quiet);
extern uint32_t w16_wifi_leeway_us(uint32_t sleep_us, uint32_t w12_lw, bool poll_custom, uint32_t stage, bool dark, bool coalesce, uint32_t quiet);
extern uint32_t w16_wifi_next_quiet(uint32_t cur_quiet, bool dark, uint32_t stage, bool ctrl_tx_recent,
    uint64_t prev_deliv, uint64_t cur_deliv, uint64_t prev_drop, uint64_t cur_drop, bool *suppressed_out);

static void
test_adsp_w16(void)
{
	/* Stream opcodes: OP_WRITE, OP_READ, OP_WRITE_DONE, OP_READ_DONE */
	assert(redwood_adsp_gpr_is_stream_tx_w16(0x0400100au));
	assert(redwood_adsp_gpr_is_stream_tx_w16(0x0400100bu));
	assert(!redwood_adsp_gpr_is_stream_tx_w16(0x05001004u));
	assert(!redwood_adsp_gpr_is_stream_tx_w16(0x01001001u));
	assert(!redwood_adsp_gpr_is_stream_tx_w16(0u));

	assert(redwood_adsp_gpr_is_stream_rx_w16(0x05001004u));
	assert(redwood_adsp_gpr_is_stream_rx_w16(0x05001005u));
	assert(!redwood_adsp_gpr_is_stream_rx_w16(0x0400100bu));
	assert(!redwood_adsp_gpr_is_stream_rx_w16(0x01001001u));
	assert(!redwood_adsp_gpr_is_stream_rx_w16(0u));

	/* Dark streaming backoff (exact 6 ms timeout, matching v22 cadence) */
	assert(redwood_adsp_link_wait_us_w16(1000u, 0u,  true,  0u, true,  true)  == 1000u);
	assert(redwood_adsp_link_wait_us_w16(1000u, 1u,  true,  0u, true,  true)  == 6000u);
	assert(redwood_adsp_link_wait_us_w16(6000u, 2u,  true,  0u, true,  true)  == 6000u);
	assert(redwood_adsp_link_wait_us_w16(6000u, 49u, true,  0u, true,  true)  == 6000u);
	assert(redwood_adsp_link_wait_us_w16(50000u, 50u, true, 0u, true,  true)  == 50000u);
	assert(redwood_adsp_link_wait_us_w16(1000u, 20u, true,  1u, true,  true)  == 1000u);
	assert(redwood_adsp_link_wait_us_w16(1000u, 20u, true,  0u, false, true)  == 1000u);
	assert(redwood_adsp_link_wait_us_w16(1000u, 20u, true,  0u, true,  false) == 1000u);

	/* Bright streaming backoff */
	assert(redwood_adsp_link_wait_us_w16(1000u, 0u,  false, 0u, true,  true)  == 1000u);
	assert(redwood_adsp_link_wait_us_w16(1000u, 1u,  false, 0u, true,  true)  == 4000u);
	assert(redwood_adsp_link_wait_us_w16(4000u, 20u, false, 0u, true,  true)  == 4000u);
	assert(redwood_adsp_link_wait_us_w16(10000u, 50u, false, 0u, true, true)  == 10000u);
	assert(redwood_adsp_link_wait_us_w16(1000u, 10u, false, 1u, true,  true)  == 1000u);
	assert(redwood_adsp_link_wait_us_w16(1000u, 10u, false, 0u, false, true)  == 1000u);
	assert(redwood_adsp_link_wait_us_w16(1000u, 1u,  false, 0u, true,  false) == 1000u);

	/* Dark leeway: streaming (<50 ms) strictly stays 0 us; deep idle keeps base_leeway_us */
	assert(redwood_adsp_link_dark_leeway_us_w16(0u, 6000u, true,  true,  true,  true)  == 0u);
	assert(redwood_adsp_link_dark_leeway_us_w16(0u, 8000u, true,  true,  true,  true)  == 0u);
	assert(redwood_adsp_link_dark_leeway_us_w16(0u, 4000u, true,  true,  true,  true)  == 0u);
	assert(redwood_adsp_link_dark_leeway_us_w16(0u, 6000u, false, true,  true,  true)  == 0u);
	assert(redwood_adsp_link_dark_leeway_us_w16(0u, 6000u, true,  false, true,  true)  == 0u);
	assert(redwood_adsp_link_dark_leeway_us_w16(0u, 6000u, true,  true,  false, true)  == 0u);
	assert(redwood_adsp_link_dark_leeway_us_w16(0u, 6000u, true,  true,  true,  false) == 0u);
	assert(redwood_adsp_link_dark_leeway_us_w16(50000u, 200000u, true, true, true, true) == 50000u);
	printf("W16_ADSP_TEST_PASS\n");
}

static void
test_feeder_park_w16(void)
{
	/* Hey Siri active (mic_wants=1), silent playback, amps off, AEC off -> PARK allowed */
	assert(hakios_dada_feeder_can_park_w16(true, true,  false, 0u, 0u, 1u, false, false, 250u, 10000u, 4000u, 5000u, 10000u, true));
	assert(hakios_dada_feeder_can_park_w16(true, false, false, 0u, 0u, 1u, false, false, 500u, 20000u, 4000u, 5000u, 10000u, true));
	assert(hakios_dada_feeder_can_park_w16(true, true,  false, 0u, 0u, 1u, false, false, 250u, 10000u, 0u,    5000u, 10000u, true));

	/* Guard rejections */
	assert(!hakios_dada_feeder_can_park_w16(false, true,  false, 0u, 0u, 1u, false, false, 250u, 10000u, 4000u, 5000u, 10000u, true)); /* idle_en=0 */
	assert(!hakios_dada_feeder_can_park_w16(true,  true,  true,  0u, 0u, 1u, false, false, 250u, 10000u, 4000u, 5000u, 10000u, true)); /* amps_on */
	assert(!hakios_dada_feeder_can_park_w16(true,  true,  false, 1u, 0u, 1u, false, false, 250u, 10000u, 4000u, 5000u, 10000u, true)); /* vmode=1 */
	assert(!hakios_dada_feeder_can_park_w16(true,  true,  false, 2u, 0u, 1u, false, false, 250u, 10000u, 4000u, 5000u, 10000u, true)); /* vmode=2 */
	assert(!hakios_dada_feeder_can_park_w16(true,  true,  false, 0u, 1u, 1u, false, false, 250u, 10000u, 4000u, 5000u, 10000u, true)); /* ring_avail */
	assert(!hakios_dada_feeder_can_park_w16(true,  true,  false, 0u, 0u, 1u, true,  false, 250u, 10000u, 4000u, 5000u, 10000u, true)); /* aec_active */
	assert(!hakios_dada_feeder_can_park_w16(true,  true,  false, 0u, 0u, 1u, false, true,  250u, 10000u, 4000u, 5000u, 10000u, true)); /* depop_busy */
	assert(!hakios_dada_feeder_can_park_w16(true,  true,  false, 0u, 0u, 1u, false, false, 249u, 10000u, 4000u, 5000u, 10000u, true)); /* dark periods */
	assert(!hakios_dada_feeder_can_park_w16(true,  false, false, 0u, 0u, 1u, false, false, 499u, 20000u, 4000u, 5000u, 10000u, true)); /* bright periods */
	assert(!hakios_dada_feeder_can_park_w16(true,  true,  false, 0u, 0u, 1u, false, false, 250u, 8000u,  4000u, 5000u, 10000u, true)); /* dark quiet ticks */
	assert(!hakios_dada_feeder_can_park_w16(true,  false, false, 0u, 0u, 1u, false, false, 500u, 13000u, 4000u, 5000u, 10000u, true)); /* bright quiet ticks */
	assert(!hakios_dada_feeder_can_park_w16(true,  true,  false, 0u, 0u, 1u, false, false, 250u, 3000u,  4000u, 5000u, 10000u, true)); /* monotonic */

	/* Existing w21 path with mic_wants=0 still parks even when aec_active=true (no regression vs w21) */
	assert(hakios_dada_feeder_can_park_w16(true, true, false, 0u, 0u, 0u, true, false, 250u, 10000u, 4000u, 5000u, 10000u, true));
	printf("W16_FEEDER_PARK_TEST_PASS\n");
}

static void
test_wifi_w16(void)
{
	bool sup = false;

	/* Bright deep-idle acceleration (quiet 60 vs 250) */
	assert(w16_wifi_idle_sleep_us(8000u, false, 8u, false, 59u)  == 8000u);
	assert(w16_wifi_idle_sleep_us(8000u, false, 8u, false, 60u)  == 16000u);
	assert(w16_wifi_idle_sleep_us(150u,  false, 8u, false, 60u)  == 150u);
	assert(w16_wifi_idle_sleep_us(8000u, true,  8u, false, 100u) == 8000u);
	assert(w16_wifi_idle_sleep_us(8000u, false, 7u, false, 100u) == 8000u);
	assert(w16_wifi_idle_sleep_us(80000u, false, 8u, true, 100u) == 80000u);

	/* Bright leeway */
	assert(w16_wifi_leeway_us(16000u, 0u, false, 8u, false, true,  59u) == 0u);
	assert(w16_wifi_leeway_us(16000u, 0u, false, 8u, false, true,  60u) == 4000u);
	assert(w16_wifi_leeway_us(16000u, 0u, false, 8u, false, false, 60u) == 0u);
	assert(w16_wifi_leeway_us(16000u, 0u, true,  8u, false, true,  60u) == 0u);
	assert(w16_wifi_leeway_us(80000u, 20000u, false, 8u, true, true, 60u) == 20000u);

	/* Beacon/mgmt quiet preservation */
	assert(w16_wifi_next_quiet(120u, false, 8u, false, 500u, 500u, 10u, 10u, &sup) == 120u && sup);
	assert(w16_wifi_next_quiet(120u, true,  8u, false, 500u, 500u, 10u, 11u, &sup) == 120u && sup);
	assert(w16_wifi_next_quiet(120u, true,  8u, false, 500u, 500u, 10u, 10u, &sup) == 120u && sup);
	assert(w16_wifi_next_quiet(120u, false, 8u, false, 500u, 501u, 10u, 10u, &sup) == 0u && !sup);
	assert(w16_wifi_next_quiet(120u, false, 8u, true,  500u, 500u, 10u, 10u, &sup) == 0u && !sup);
	assert(w16_wifi_next_quiet(120u, false, 7u, false, 500u, 500u, 10u, 10u, &sup) == 0u && !sup);
	printf("W16_WIFI_TEST_PASS\n");
}

int
main(void)
{
	test_adsp_w16();
	test_feeder_park_w16();
	test_wifi_w16();
	printf("W16_POWER_HOST_TESTS_PASS\n");
	return 0;
}
"""


def _extract_wifi_w16_shim(wifi_txt: str) -> str:
    m_def1 = re.search(r"#define WIFI_BRIGHT_ASSOC_DEEP_QUIET.*", wifi_txt)
    m_w16_1 = re.search(
        r"/\* ---- Pure w16_power Wi-Fi bright deep-idle & beacon quiet helpers.*?/\* ---- End pure w16_power Wi-Fi bright deep-idle helpers.*?\*/",
        wifi_txt,
        flags=re.S,
    )
    m_w5 = re.search(
        r"/\* ---- Pure Wave-5 dark multicast noise quiet-preservation helper.*?/\* ---- End pure Wave-5 dark multicast noise quiet-preservation helper.*?\*/",
        wifi_txt,
        flags=re.S,
    )
    m_w16_2 = re.search(
        r"/\* ---- Pure w16_power Wi-Fi beacon/mgmt quiet preservation helper.*?/\* ---- End pure w16_power Wi-Fi beacon/mgmt quiet preservation helper.*?\*/",
        wifi_txt,
        flags=re.S,
    )
    assert m_def1 and m_w16_1 and m_w5 and m_w16_2, "Failed to extract Wi-Fi w16 helpers from hakios_dada_wifi.c"
    defs = re.findall(r"#define WIFI_BRIGHT_[A-Z0-9_]+\s+[0-9]+u", wifi_txt)
    return "\n".join([
        "#include <stdbool.h>",
        "#include <stddef.h>",
        "#include <stdint.h>",
        *defs,
        m_w16_1.group(0),
        m_w5.group(0),
        m_w16_2.group(0),
        "uint32_t w16_wifi_idle_sleep_us(uint32_t w12_us, bool poll_custom, uint32_t stage, bool dark, uint32_t quiet) {",
        "    return wifi_idle_sleep_us_w16(w12_us, poll_custom, stage, dark, quiet);",
        "}",
        "uint32_t w16_wifi_leeway_us(uint32_t sleep_us, uint32_t w12_lw, bool poll_custom, uint32_t stage, bool dark, bool coalesce, uint32_t quiet) {",
        "    return wifi_leeway_us_w16(sleep_us, w12_lw, poll_custom, stage, dark, coalesce, quiet);",
        "}",
        "uint32_t w16_wifi_next_quiet(uint32_t cur_quiet, bool dark, uint32_t stage, bool ctrl_tx_recent, uint64_t prev_deliv, uint64_t cur_deliv, uint64_t prev_drop, uint64_t cur_drop, bool *suppressed_out) {",
        "    return wifi_w16_next_quiet_on_moved(cur_quiet, dark, stage, ctrl_tx_recent, prev_deliv, cur_deliv, prev_drop, cur_drop, suppressed_out);",
        "}",
    ]) + "\n"


def main() -> None:
    for p in (ADSP_C, DAUDIO_C, WIFI_C):
        assert p.is_file(), f"missing {p}"
        assert b"\r" not in p.read_bytes(), f"CR byte found in {p}"
    wifi_shim = _extract_wifi_w16_shim(WIFI_C.read_text(encoding="utf-8"))

    compilers = []
    for name in ("clang", "gcc"):
        cc = shutil.which(name)
        if cc:
            compilers.append((name, cc))
    assert compilers, "No clang or gcc found"

    with tempfile.TemporaryDirectory(prefix="w16_power_test_") as td:
        td_p = Path(td)
        wifi_c = td_p / "wifi_w16_shim.c"
        harness_c = td_p / "harness.c"
        wifi_c.write_text(wifi_shim, encoding="utf-8")
        harness_c.write_text(HARNESS_C, encoding="utf-8")

        for name, cc in compilers:
            exe = td_p / f"test_{name}"
            cmd = [cc, "-std=c11", "-O2", "-g", "-Wall", "-Wextra", "-Werror"]
            if name == "clang":
                cmd += ["-fsanitize=address,undefined", "-fno-omit-frame-pointer"]
            cmd += [
                "-DHAKIOS_DAUDIO_HOST_TEST=1",
                "-DHAKIOS_ADSP_LINK_HOST_TEST=1",
                str(DAUDIO_C), str(ADSP_C), str(wifi_c), str(harness_c), "-o", str(exe),
            ]
            res = subprocess.run(cmd, capture_output=True, text=True)
            if res.returncode != 0:
                raise RuntimeError(f"{name} build failed:\n{res.stdout}\n{res.stderr}")
            env = dict(os.environ)
            env["ASAN_OPTIONS"] = (
                "detect_leaks=0:halt_on_error=1:abort_on_error=1"
                if sys.platform == "darwin"
                else "detect_leaks=1:halt_on_error=1:abort_on_error=1"
            )
            env["UBSAN_OPTIONS"] = "print_stacktrace=1:halt_on_error=1"
            run = subprocess.run([str(exe)], capture_output=True, text=True, env=env)
            if run.returncode != 0 or "W16_POWER_HOST_TESTS_PASS" not in run.stdout:
                raise RuntimeError(f"{name} test failed:\n{run.stdout}\n{run.stderr}")
            print(f"[{name}] OK:\n" + "\n".join("  " + ln for ln in run.stdout.strip().splitlines()))


if __name__ == "__main__":
    main()
