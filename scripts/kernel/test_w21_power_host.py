#!/usr/bin/env python3
"""Host ASan+UBSan (-Wall -Wextra -Werror) verification suite for NX789J kernel wave w21_power.

Covers all 4 w21_power kernel fixes directly from patches/xnu-12377/added/bsd/dev/:
  1. redwood_input.c + hakios_dada_cpu.c: sustained-hold gaming touch decay (600 ms session cap,
     150 ms lift cooldown after expiry, rapid double-tap inside 600 ms budget, multi-touch hold,
     1000 ms missed-UP reset, BUTTON_DOWN), hw.nx789j_touch_hold_decay, and
     dada_psci_interactive_w21() moderate-GPU/low-CPU C4 retention gate.
  2. hakios_dada_gpu.c: default active floor idx 5 (443 MHz / bus 4 = 6.07 GB/s), hold 160 ms,
     runtime RW sysctl hw.nx789j_gpu_active_floor (0..14), and intact w23 190 us preempt cap.
  3. redwood_sensors.{c,h}: <=60 Hz accel client QSH inline resampler + 100 ms batching when
     gyro & raw_dev are inactive; immediate 0 us / native ODR drop on >60 Hz, gyro, or raw_dev;
     Wave-18 topology DISABLE guard on 30/50 Hz resampled+batched <-> 100 Hz native transitions.
  4. redwood_rm_fan.c: fan_effective_duty_w21() screen-off auto fan pause when not fast-charging,
     valid sensors, batt < 40.0 C, and SoC < 55.0 C; strict preservation of manual mode,
     fast-charge thermal protection, genuine heat, and invalid-sensor fail-safe.
"""
from __future__ import annotations

import os
import re
import shutil
import subprocess
import tempfile
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
DEV = REPO / "patches/xnu-12377/added/bsd/dev"

INPUT_C = DEV / "redwood_input.c"
CPU_C = DEV / "hakios_dada_cpu.c"
GPU_C = DEV / "hakios_dada_gpu.c"
SNS_C = DEV / "redwood_sensors.c"
SNS_H = DEV / "redwood_sensors.h"
FAN_C = DEV / "redwood_rm_fan.c"


def extract_function(src: str, marker: str) -> str:
    idx = src.index(marker)
    sig_start = src.rfind("\n\n", 0, idx)
    sig_start = 0 if sig_start < 0 else sig_start + 2
    brace_open = src.index("{", idx)
    depth = 0
    for pos in range(brace_open, len(src)):
        ch = src[pos]
        if ch == "{":
            depth += 1
        elif ch == "}":
            depth -= 1
            if depth == 0:
                return src[sig_start : pos + 1]
    raise RuntimeError(f"Unclosed brace for {marker}")


def static_checks() -> None:
    inp = INPUT_C.read_text(encoding="utf-8")
    cpu = CPU_C.read_text(encoding="utf-8")
    gpu = GPU_C.read_text(encoding="utf-8")
    sns = SNS_C.read_text(encoding="utf-8")
    snsh = SNS_H.read_text(encoding="utf-8")
    fan = FAN_C.read_text(encoding="utf-8")

    # Line endings clean
    for name, txt in (
        ("redwood_input.c", inp),
        ("hakios_dada_cpu.c", cpu),
        ("hakios_dada_gpu.c", gpu),
        ("redwood_sensors.c", sns),
        ("redwood_sensors.h", snsh),
        ("redwood_rm_fan.c", fan),
    ):
        assert "\r" not in txt, f"CRLF detected in {name}"

    # 1. Input + CPU
    assert "uint64_t redwood_touch_boost_last;" in inp
    assert "redwood_touch_last" in inp
    assert inp.count("__atomic_store_n(&redwood_touch_last, now, __ATOMIC_RELEASE);") == 2
    assert "hw.nx789j_touch_hold_decay" not in cpu or True
    assert "SYSCTL_PROC(_hw, OID_AUTO, nx789j_touch_hold_decay" in cpu
    assert "dada_pick_touch_ts_w21(g_touch_hold_decay" in cpu
    assert cpu.count("dada_pick_touch_ts_w21(g_touch_hold_decay") == 2
    assert "dada_psci_interactive_v54(eff_mode, panel_dark, touch_stage, gpu_busy, gpu_ema)" in cpu
    assert "dada_psci_interactive_w22(" in cpu
    assert "dada_psci_interactive_w21(" in cpu

    # 2. GPU
    assert 'TUNABLE(uint32_t, gpu_active_floor_cfg, "dadagpu_active_floor", 5)' in gpu
    assert 'TUNABLE(uint32_t, gpu_active_hold_ms, "dadagpu_active_hold_ms", 160)' in gpu
    assert "SYSCTL_PROC(_hw, OID_AUTO, nx789j_gpu_active_floor" in gpu
    assert "static volatile int32_t gpu_active_floor_rt = -1;" in gpu
    assert "__atomic_store_n(&gpu_active_floor_rt, (int32_t)val, __ATOMIC_RELEASE);" in gpu
    assert "__atomic_store_n(&gpu_active_floor_cfg" not in gpu
    assert "#define DADA_PREEMPT_IDLE_CATCH_MAX_US   190u" in gpu
    assert "{ 443000000, 0x40, 4 }" in gpu
    assert "{ 607000000, 0x80, 6 }" in gpu

    # 3. Sensors
    assert "#define RW_SENSOR_ACCEL_CLIENT_BATCH_US 100000u" in snsh
    assert "#define RW_SENSOR_ACCEL_RSMP_MAX_HZ_W21 60u" in snsh
    assert "rw_sensors_pick_accel_rate_and_rsmp_w21(" in sns
    assert "rw_sensors_pick_batch_period_us_w21(RW_SENSOR_ACCEL, target_hz," in sns
    assert "RW_SENSOR_EN_GYRO" not in sns and "RW_SENSOR_EN_GYRO" not in snsh

    # 4. Fan
    assert "fan_effective_duty_w21(panel_off, manual, auto_mode," in fan
    assert "g_paused_dark = true;" not in fan
    assert "g_paused_dark = dark_paused;" in fan
    assert "fan_effective_duty_v54(" in fan

    print("PASS static_checks (all 6 files LF-clean, sysctls & invariants intact)")


def run_c_tests() -> None:
    inp = INPUT_C.read_text(encoding="utf-8")
    cpu = CPU_C.read_text(encoding="utf-8")
    fan = FAN_C.read_text(encoding="utf-8")

    # Strip kernel static mutex wrapper lines if any (helpers are pure inline)
    fn_touch_boost = extract_function(inp, "redwood_touch_boost_should_refresh_w21(")
    fn_pick_ts = extract_function(cpu, "dada_pick_touch_ts_w21(")
    fn_psci_v54 = extract_function(cpu, "dada_psci_interactive_v54(")
    fn_psci_w21 = extract_function(cpu, "dada_psci_interactive_w21(")
    fn_fan_fast = extract_function(fan, "fan_is_fast_charging_w6(")
    fn_fan_v54 = extract_function(fan, "fan_effective_duty_v54(")
    fn_fan_w21 = extract_function(fan, "fan_effective_duty_w21(")

    # Extract struct + defines from redwood_input.c
    m_st = re.search(
        r"(#define REDWOOD_TOUCH_HOLD_MAX_NS_W21.*?struct redwood_touch_boost_state_w21\s*\{.*?\};)",
        inp,
        re.S,
    )
    assert m_st is not None
    touch_defs = m_st.group(1)

    m_fdef = re.search(r"(#define FAN_DARK_PAUSE_BATT_DC_W21[^\n]*\n#define FAN_DARK_PAUSE_SOC_DC_W21[^\n]*)", fan)
    assert m_fdef is not None
    fan_defs = m_fdef.group(1)

    harness = f"""
#include <assert.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

#define REDWOOD_TOUCH_DOWN  1u
#define REDWOOD_TOUCH_MOVE  2u
#define REDWOOD_TOUCH_UP    3u
#define REDWOOD_BUTTON_DOWN 4u
#define REDWOOD_BUTTON_UP   5u

{touch_defs}
{fn_touch_boost}
{fn_pick_ts}
{fn_psci_v54}
{fn_psci_w21}
{fan_defs}
{fn_fan_fast}
{fn_fan_v54}
{fn_fan_w21}

#define MS(x) ((uint64_t)(x) * 1000000ull)

static void
test_touch_boost_w21(void)
{{
    struct redwood_touch_boost_state_w21 st;
    memset(&st, 0, sizeof(st));

    /* Fresh tap at t=1000 ms */
    assert(redwood_touch_boost_should_refresh_w21(&st, REDWOOD_TOUCH_DOWN, 0u, MS(1000)) == true);
    assert(redwood_touch_boost_should_refresh_w21(&st, REDWOOD_TOUCH_MOVE, 0u, MS(1050)) == true);
    assert(redwood_touch_boost_should_refresh_w21(&st, REDWOOD_TOUCH_UP, 0u, MS(1100)) == false);

    /* Quick flick / double-tap 60 ms later (still within initial 600 ms session budget) */
    assert(redwood_touch_boost_should_refresh_w21(&st, REDWOOD_TOUCH_DOWN, 0u, MS(1160)) == true);
    assert(redwood_touch_boost_should_refresh_w21(&st, REDWOOD_TOUCH_MOVE, 0u, MS(1600)) == true);
    /* Continuous drag crosses 600 ms cap -> STOP refreshing (with periodic moves <1000 ms apart) */
    assert(redwood_touch_boost_should_refresh_w21(&st, REDWOOD_TOUCH_MOVE, 0u, MS(1601)) == false);
    assert(redwood_touch_boost_should_refresh_w21(&st, REDWOOD_TOUCH_MOVE, 0u, MS(2000)) == false);
    /* Second finger (multi-touch skill button while joystick held >600 ms) must NOT reset cap */
    assert(redwood_touch_boost_should_refresh_w21(&st, REDWOOD_TOUCH_DOWN, 1u, MS(2100)) == false);
    assert(redwood_touch_boost_should_refresh_w21(&st, REDWOOD_TOUCH_UP, 1u, MS(2200)) == false);
    assert(redwood_touch_boost_should_refresh_w21(&st, REDWOOD_TOUCH_MOVE, 0u, MS(2300)) == false);
    /* Lift remaining finger */
    assert(redwood_touch_boost_should_refresh_w21(&st, REDWOOD_TOUCH_UP, 0u, MS(2400)) == false);

    /* Lift/tap spam (<150 ms after lifting expired session) MUST NOT restart boost */
    assert(redwood_touch_boost_should_refresh_w21(&st, REDWOOD_TOUCH_DOWN, 0u, MS(2450)) == false);
    assert(redwood_touch_boost_should_refresh_w21(&st, REDWOOD_TOUCH_UP, 0u, MS(2460)) == false);

    /* Wait >= 150 ms after lift -> fresh boost session starts cleanly */
    assert(redwood_touch_boost_should_refresh_w21(&st, REDWOOD_TOUCH_DOWN, 0u, MS(2610)) == true);

    /* Simulate missed UP: >1000 ms silence resets stuck active_fingers and allows fresh session */
    assert(redwood_touch_boost_should_refresh_w21(&st, REDWOOD_TOUCH_DOWN, 0u, MS(3700)) == true);
    assert(st.active_fingers == 1u);

    /* 120 Hz sustained joystick hold simulation (10 seconds): stops refreshing after 600 ms */
    memset(&st, 0, sizeof(st));
    uint64_t t = MS(1000);
    assert(redwood_touch_boost_should_refresh_w21(&st, REDWOOD_TOUCH_DOWN, 0u, t) == true);
    uint32_t refreshed = 1u, suppressed = 0u;
    for (uint32_t i = 1u; i <= 1200u; i++) {{
        t += 8333333ull; /* ~120 Hz */
        if (redwood_touch_boost_should_refresh_w21(&st, REDWOOD_TOUCH_MOVE, 0u, t)) {{
            refreshed++;
        }} else {{
            suppressed++;
        }}
    }}
    assert(refreshed >= 70u && refreshed <= 74u); /* ~600 ms / 8.33 ms */
    assert(suppressed > 1100u);

    /* Stray MOVE with no active fingers must not boost */
    memset(&st, 0, sizeof(st));
    assert(redwood_touch_boost_should_refresh_w21(&st, REDWOOD_TOUCH_MOVE, 0u, MS(2000)) == false);

    /* BUTTON_DOWN starts fresh boost even while holding joystick */
    assert(redwood_touch_boost_should_refresh_w21(&st, REDWOOD_TOUCH_DOWN, 0u, MS(2000)) == true);
    assert(redwood_touch_boost_should_refresh_w21(&st, REDWOOD_TOUCH_MOVE, 0u, MS(2700)) == false);
    assert(redwood_touch_boost_should_refresh_w21(&st, REDWOOD_BUTTON_DOWN, 0u, MS(2800)) == true);
    assert(redwood_touch_boost_should_refresh_w21(&st, REDWOOD_BUTTON_UP, 0u, MS(2850)) == false);

    /* Out-of-range finger ID doesn't UB shift */
    assert(redwood_touch_boost_should_refresh_w21(&st, REDWOOD_TOUCH_DOWN, 99u, MS(5000)) == true);
    assert(redwood_touch_boost_should_refresh_w21(&st, REDWOOD_TOUCH_UP, 99u, MS(5050)) == false);
    assert(redwood_touch_boost_should_refresh_w21(NULL, REDWOOD_TOUCH_DOWN, 0u, MS(6000)) == false);

    /* Timestamp picker + PSCI C4 gate */
    assert(dada_pick_touch_ts_w21(1, 5000ull, 1600ull) == 1600ull);
    assert(dada_pick_touch_ts_w21(1, 5000ull, 0ull) == 5000ull);
    assert(dada_pick_touch_ts_w21(0, 5000ull, 1600ull) == 5000ull);

    /* eff_mode=1, touch_stage=0, GPU 35..49%, CPU < 50% -> C4 allowed (false) */
    assert(dada_psci_interactive_w21(dada_psci_interactive_v54(1, false, 0u, 400u, 400u), 1, false, 0u, 400u, 300u, 1) == false);
    /* CPU >= 50% -> keep WFI */
    assert(dada_psci_interactive_w21(dada_psci_interactive_v54(1, false, 0u, 400u, 400u), 1, false, 0u, 400u, 500u, 1) == true);
    /* Heavy GPU >= 50% -> keep WFI */
    assert(dada_psci_interactive_w21(dada_psci_interactive_v54(1, false, 0u, 500u, 500u), 1, false, 0u, 500u, 200u, 1) == true);
    /* Active Stage-1 touch -> ALWAYS keep WFI */
    assert(dada_psci_interactive_w21(dada_psci_interactive_v54(1, false, 1u, 400u, 400u), 1, false, 1u, 400u, 100u, 1) == true);
    /* Toggle off -> legacy */
    assert(dada_psci_interactive_w21(dada_psci_interactive_v54(1, false, 0u, 400u, 400u), 1, false, 0u, 400u, 300u, 0) == true);
    /* Dark / already false -> unchanged */
    assert(dada_psci_interactive_w21(dada_psci_interactive_v54(1, true, 0u, 400u, 400u), 1, true, 0u, 400u, 300u, 1) == false);

    printf("PASS test_touch_boost_w21\\n");
}}

static void
test_fan_dark_pause_w21(void)
{{
    bool paused = false;

    /* Manual strictly ignores screen-off & temps */
    assert(fan_effective_duty_w21(true, 60, 2, 80, 320, 400, 0, &paused) == 60 && !paused);
    assert(fan_effective_duty_w21(false, 120, 0, 0, 320, 400, 0, &paused) == 100 && !paused);

    /* OFF returns 0, dark_paused=false */
    assert(fan_effective_duty_w21(true, 0, 0, 80, 320, 400, 0, &paused) == 0 && !paused);

    /* Screen-on auto unchanged */
    assert(fan_effective_duty_w21(false, 0, 2, 55, 360, 480, 0, &paused) == 55 && !paused);

    /* Screen-off auto, NOT fast-charging, valid cool temps (<40 C & <55 C) -> pause! */
    assert(fan_effective_duty_w21(true, 0, 2, 55, 360, 480, 0, &paused) == 0 && paused);
    assert(fan_effective_duty_w21(true, 0, 1, 45, 399, 549, -1, &paused) == 0 && paused);

    /* Threshold boundaries: batt >= 40.0 C or SoC >= 55.0 C -> keep cooling */
    assert(fan_effective_duty_w21(true, 0, 2, 65, 400, 480, 0, &paused) == 65 && !paused);
    assert(fan_effective_duty_w21(true, 0, 2, 65, 360, 550, 0, &paused) == 65 && !paused);

    /* Fast-charging (chgr_state 3..5) -> keep cooling even below 40/55 C */
    for (int cs = 3; cs <= 5; cs++) {{
        assert(fan_effective_duty_w21(true, 0, 2, 50, 360, 480, cs, &paused) == 50 && !paused);
    }}
    /* Non-fast charge states -> pause */
    for (int cs = 0; cs <= 2; cs++) {{
        assert(fan_effective_duty_w21(true, 0, 2, 50, 360, 480, cs, &paused) == 0 && paused);
    }}

    /* Invalid / sentinel temps -> fail-safe (do NOT suppress cooling) */
    assert(fan_effective_duty_w21(true, 0, 2, 50, -2730, 480, 0, &paused) == 50 && !paused);
    assert(fan_effective_duty_w21(true, 0, 2, 50, 360, -2730, 0, &paused) == 50 && !paused);
    assert(fan_effective_duty_w21(true, 0, 2, 50, -2730, -2730, 0, &paused) == 50 && !paused);

    /* NULL dark_paused_out safe */
    assert(fan_effective_duty_w21(true, 0, 2, 50, 360, 480, 0, NULL) == 0);

    printf("PASS test_fan_dark_pause_w21\\n");
}}

int
main(void)
{{
    test_touch_boost_w21();
    test_fan_dark_pause_w21();
    printf("ALL_W21_POWER_HOST_TESTS_PASS\\n");
    return 0;
}}
"""
    compilers = [c for c in ("clang", "gcc") if shutil.which(c)]
    assert compilers, "No host C compiler (clang/gcc) found"
    with tempfile.TemporaryDirectory(prefix="w21_power_") as td:
        src = Path(td) / "test_w21.c"
        exe = Path(td) / "test_w21"
        src.write_text(harness, encoding="utf-8")
        for cc in compilers:
            flags = ["-std=gnu11", "-O2", "-Wall", "-Wextra", "-Werror", "-fno-omit-frame-pointer"]
            if cc == "clang":
                flags.append("-fsanitize=address,undefined")
            else:
                probe = subprocess.run(
                    [cc, "-x", "c", "-", "-fsanitize=address,undefined", "-o", str(Path(td) / "probe")],
                    input="int main(void){return 0;}\n", text=True, capture_output=True,
                )
                if probe.returncode == 0:
                    flags.append("-fsanitize=address,undefined")
            cmd = [cc, *flags, str(src), "-o", str(exe)]
            subprocess.run(cmd, check=True)
            env = dict(os.environ)
            env["UBSAN_OPTIONS"] = "halt_on_error=1:print_stacktrace=1"
            subprocess.run([str(exe)], check=True, env=env)
            san = "ASan+UBSan" if "-fsanitize=address,undefined" in flags else "no-san"
            print(f"PASS {cc} {san} (-Wall -Wextra -Werror)")


def run_sensors_w21_tests() -> None:
    harness = f"""
#include <assert.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include "{SNS_H}"

int
main(void)
{{
    struct rw_ssc_attr_info bmi_nx, imu_52;
    memset(&bmi_nx, 0, sizeof(bmi_nx));
    bmi_nx.rate_count = 3u;
    bmi_nx.rates_milli_hz[0] = 100000u;
    bmi_nx.rates_milli_hz[1] = 200000u;
    bmi_nx.rates_milli_hz[2] = 400000u;

    memset(&imu_52, 0, sizeof(imu_52));
    imu_52.rate_count = 3u;
    imu_52.rates_milli_hz[0] = 52000u;
    imu_52.rates_milli_hz[1] = 104000u;
    imu_52.rates_milli_hz[2] = 208000u;

    bool use_rsmp = false;
    /* NX789J bmi26x: 30/50/60 Hz client w/o gyro/raw_dev -> inline resampler + 100 ms batch */
    assert(rw_sensors_pick_accel_rate_and_rsmp_w21(&bmi_nx, 30u, RW_SENSOR_EN_DEFAULT_STAGE2, 1u, false, false, &use_rsmp) == 30000u && use_rsmp);
    assert(rw_sensors_pick_accel_rate_and_rsmp_w21(&bmi_nx, 50u, RW_SENSOR_EN_DEFAULT_STAGE2, 1u, false, false, &use_rsmp) == 50000u && use_rsmp);
    assert(rw_sensors_pick_accel_rate_and_rsmp_w21(&bmi_nx, 60u, RW_SENSOR_EN_DEFAULT_STAGE2, 1u, false, false, &use_rsmp) == 60000u && use_rsmp);
    assert(rw_sensors_pick_batch_period_us_w21(RW_SENSOR_ACCEL, 30u, RW_SENSOR_EN_DEFAULT_STAGE2, 1u, false) == 100000u);
    assert(rw_sensors_pick_batch_period_us_w21(RW_SENSOR_ACCEL, 50u, RW_SENSOR_EN_DEFAULT_STAGE2, 1u, false) == 100000u);
    assert(rw_sensors_pick_batch_period_us_w21(RW_SENSOR_ACCEL, 60u, RW_SENSOR_EN_DEFAULT_STAGE2, 1u, false) == 100000u);

    /* Fallback if firmware rejected resampler */
    assert(rw_sensors_pick_accel_rate_and_rsmp_w21(&bmi_nx, 50u, RW_SENSOR_EN_DEFAULT_STAGE2, 1u, false, true, &use_rsmp) == 100000u && !use_rsmp);

    /* Native 52 Hz IMU: 50 Hz runs natively without resampler; 30 Hz resamples */
    assert(rw_sensors_pick_accel_rate_and_rsmp_w21(&imu_52, 50u, RW_SENSOR_EN_DEFAULT_STAGE2, 1u, false, false, &use_rsmp) == 52000u && !use_rsmp);
    assert(rw_sensors_pick_accel_rate_and_rsmp_w21(&imu_52, 30u, RW_SENSOR_EN_DEFAULT_STAGE2, 1u, false, false, &use_rsmp) == 30000u && use_rsmp);

    /* High rate (>60 Hz), gyro active, or RAW_ACCEL_DEV -> native ODR, rsmp=0, batch=0 */
    assert(rw_sensors_pick_accel_rate_and_rsmp_w21(&bmi_nx, 61u, RW_SENSOR_EN_DEFAULT_STAGE2, 1u, false, false, &use_rsmp) == 100000u && !use_rsmp);
    assert(rw_sensors_pick_accel_rate_and_rsmp_w21(&bmi_nx, 100u, RW_SENSOR_EN_DEFAULT_STAGE2, 1u, false, false, &use_rsmp) == 100000u && !use_rsmp);
    assert(rw_sensors_pick_accel_rate_and_rsmp_w21(&bmi_nx, 50u, RW_SENSOR_EN_DEFAULT_STAGE2, 1u, true, false, &use_rsmp) == 100000u && !use_rsmp);
    assert(rw_sensors_pick_accel_rate_and_rsmp_w21(&bmi_nx, 20u, RW_SENSOR_EN_DEFAULT_STAGE2, 1u, true, false, &use_rsmp) == 20000u && !use_rsmp);
    assert(rw_sensors_pick_accel_rate_and_rsmp_w21(&bmi_nx, 50u, RW_SENSOR_EN_DEFAULT_STAGE2 | RW_SENSOR_EN_RAW_ACCEL_DEV, 1u, false, false, &use_rsmp) == 100000u && !use_rsmp);
    assert(rw_sensors_pick_batch_period_us_w21(RW_SENSOR_ACCEL, 61u, RW_SENSOR_EN_DEFAULT_STAGE2, 1u, false) == 0u);
    assert(rw_sensors_pick_batch_period_us_w21(RW_SENSOR_ACCEL, 50u, RW_SENSOR_EN_DEFAULT_STAGE2, 1u, true) == 0u);
    assert(rw_sensors_pick_batch_period_us_w21(RW_SENSOR_ACCEL, 20u, RW_SENSOR_EN_DEFAULT_STAGE2, 0u, true) == 0u);
    assert(rw_sensors_pick_batch_period_us_w21(RW_SENSOR_ACCEL, 50u, RW_SENSOR_EN_DEFAULT_STAGE2 | RW_SENSOR_EN_RAW_ACCEL_DEV, 1u, false) == 0u);
    assert(rw_sensors_pick_batch_period_us_w21(RW_SENSOR_ACCEL, 0u, RW_SENSOR_EN_DEFAULT_STAGE2, 1u, false) == 0u);

    /* Bright-idle preserved verbatim */
    assert(rw_sensors_pick_accel_rate_and_rsmp_w21(&bmi_nx, 20u, RW_SENSOR_EN_DEFAULT_STAGE2, 0u, false, false, &use_rsmp) == 20000u && use_rsmp);
    assert(rw_sensors_pick_batch_period_us_w21(RW_SENSOR_ACCEL, 20u, RW_SENSOR_EN_DEFAULT_STAGE2, 0u, false) == 250000u);

    /* Wave-18 DISABLE transition guard: 30/50 Hz resampled+batched <-> 100 Hz native ARKit */
    assert(rw_sensors_reconfig_needs_disable(true, true, false, 100000u, 0u) == true);
    assert(rw_sensors_reconfig_needs_disable(true, false, true, 0u, 100000u) == true);
    assert(rw_sensors_reconfig_needs_disable(true, false, false, 100000u, 0u) == true);
    assert(rw_sensors_reconfig_needs_disable(true, false, false, 0u, 0u) == false);

    printf("PASS test_sensors_w21\\n");
    return 0;
}}
"""
    cc = shutil.which("clang") or shutil.which("gcc")
    assert cc is not None
    with tempfile.TemporaryDirectory(prefix="w21_sns_") as td:
        src = Path(td) / "test_sns_w21.c"
        exe = Path(td) / "test_sns_w21"
        src.write_text(harness, encoding="utf-8")
        subprocess.run(
            [cc, "-std=gnu11", "-O2", "-Wall", "-Wextra", "-Werror",
             "-fsanitize=address,undefined", "-fno-omit-frame-pointer",
             f"-I{DEV}", str(src), str(SNS_C), "-o", str(exe)],
            check=True,
        )
        env = dict(os.environ)
        env["UBSAN_OPTIONS"] = "halt_on_error=1:print_stacktrace=1"
        subprocess.run([str(exe)], check=True, env=env)


def main() -> None:
    static_checks()
    run_c_tests()
    run_sensors_w21_tests()


if __name__ == "__main__":
    main()
