#!/usr/bin/env python3
"""Host ASan+UBSan (-Wall -Wextra -Werror) verification suite for NX789J kernel wave w22_gamemode.

Tests pure-C helpers extracted directly from:
  - patches/xnu-12377/added/osfmk/arm64/hakios_cpu_idle.c (per-thread TF_GAME_MODE Oryon Prime placement)
  - patches/xnu-12377/added/bsd/dev/hakios_dada_cpu.c (native Game Mode DVFS/CL5/IFPC bridge)
  - patches/xnu-12377/added/bsd/dev/hakios_dada_gpu.c (Game Mode floor elevation + Bug #2 max_idx cap fix)
Plus refcount lifecycle simulation matching osfmk/kern/task.c (idempotency, overlap, termination, underflow).
"""
from __future__ import annotations

import os
import re
import shutil
import subprocess
import tempfile
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
IDLE_C = REPO / "patches/xnu-12377/added/osfmk/arm64/hakios_cpu_idle.c"
CPU_C = REPO / "patches/xnu-12377/added/bsd/dev/hakios_dada_cpu.c"
GPU_C = REPO / "patches/xnu-12377/added/bsd/dev/hakios_dada_gpu.c"


def extract_block(src: str, start_marker: str, end_marker: str) -> str:
    s = src.index(start_marker)
    e = src.index(end_marker, s) + len(end_marker)
    return src[s:e]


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
    idle = IDLE_C.read_text(encoding="utf-8")
    cpu = CPU_C.read_text(encoding="utf-8")
    gpu = GPU_C.read_text(encoding="utf-8")

    for name, txt in (
        ("hakios_cpu_idle.c", idle),
        ("hakios_dada_cpu.c", cpu),
        ("hakios_dada_gpu.c", gpu),
    ):
        assert "\r" not in txt, f"CRLF detected in {name}"

    assert "hakios_should_migrate_perf_to_prime_gm(" in idle
    assert "hakios_should_override_idle_hint_gm(" in idle
    assert "hakios_pick_idle_cpu_gm(" in idle
    assert "hakios_cpu_idle_set_game_mode(" in idle
    assert "hakios_prime_sched_stats_w22(" in idle
    assert "os_atomic_store(&hakios_sched_game_mode_active, 0u, release);" in idle

    assert "static volatile int      g_game_mode_bridge = 1;" in cpu
    assert "SYSCTL_PROC(_hw, OID_AUTO, nx789j_game_mode_bridge" in cpu
    assert "SYSCTL_PROC(_hw, OID_AUTO, nx789j_game_mode_active" in cpu
    assert "SYSCTL_PROC(_hw, OID_AUTO, nx789j_game_mode_tasks" in cpu
    assert "hakios_dada_cpu_game_mode_active(void)" in cpu
    assert "hakios_dada_cpu_game_mode_notify(__unused uint32_t active_tasks)" in cpu
    assert "char buf[1280];" in cpu
    assert " gm=%u/%u/%llu/%llu/%llu" in cpu
    # w21 invariants untouched
    assert "SYSCTL_PROC(_hw, OID_AUTO, nx789j_touch_hold_decay" in cpu
    assert cpu.count("dada_pick_touch_ts_w21(g_touch_hold_decay") == 2

    assert "dada_gpu_game_mode_floor_cfg_w22(" in gpu
    assert "dada_gpu_cap_active_floor_w22(" in gpu
    assert gpu.count("dada_gpu_cap_active_floor_w22(") >= 3  # def + poller + apply
    assert 'TUNABLE(uint32_t, gpu_active_floor_cfg, "dadagpu_active_floor", 5)' in gpu
    assert "static volatile int32_t gpu_active_floor_rt = -1;" in gpu
    assert "#define DADA_PREEMPT_IDLE_CATCH_MAX_US   190u" in gpu
    print("PASS static_checks (LF-clean, w22 sysctls & w21 invariants intact)")


def run_c_tests() -> None:
    idle = IDLE_C.read_text(encoding="utf-8")
    cpu = CPU_C.read_text(encoding="utf-8")
    gpu = GPU_C.read_text(encoding="utf-8")

    # Extract pure scheduler chain from hakios_cpu_idle.c
    idle_base = extract_block(
        idle,
        "/* ---- Pure Oryon Prime-aware idle CPU selection",
        "/* ---- End pure Oryon Prime-aware idle CPU selection --------------------------------------------- */",
    )
    idle_v54 = extract_block(idle, "/* V54_PRIME_STICKY_PURE_START */", "/* V54_PRIME_STICKY_PURE_END */")
    idle_w46 = extract_block(idle, "/* W46_COMPUTE_UPMIGRATE_PURE_START */", "/* W46_COMPUTE_UPMIGRATE_PURE_END */")
    idle_w22 = extract_block(idle, "/* W22_GAME_MODE_SCHED_PURE_START */", "/* W22_GAME_MODE_SCHED_PURE_END */")

    # Strip __attribute__((unused)) noise isn't needed; gcc/clang accept it cleanly
    cpu_w22 = extract_block(cpu, "/* W22_GAME_MODE_CPU_PURE_START */", "/* W22_GAME_MODE_CPU_PURE_END */")
    gpu_w22 = extract_block(gpu, "/* W22_GAME_MODE_GPU_PURE_START */", "/* W22_GAME_MODE_GPU_PURE_END */")
    gpu_clamp = extract_function(gpu, "dada_gpu_clamp_speed_index(")
    gpu_r1_burst = extract_function(gpu, "dada_gpu_r1_inflight_burst_active(")
    gpu_hot = extract_function(gpu, "dada_gpu_active_floor_index_hot(")
    gpu_burst = extract_function(gpu, "dada_gpu_active_floor_index_burst(")
    gpu_v70 = extract_function(gpu, "dada_gpu_active_floor_index_v70(")

    m_defs = re.search(r"(#define DADA_GPU_ACTIVE_HOLD_MAX_MS[^\n]*.*?)static inline uint32_t\s*\ndada_gpu_active_floor_index_hot", gpu, re.S)
    gpu_defs = ""
    if m_defs:
        gpu_defs = m_defs.group(1)
    else:
        lines = []
        for pat in (
            r"#define DADA_GPU_ACTIVE_[A-Z0-9_]+\s+.*",
            r"#define DADA_GPU_R1_[A-Z0-9_]+\s+.*",
            r"#define DADA_GPU_BURST_[A-Z0-9_]+\s+.*",
            r"#define DADA_GPU_MID_[A-Z0-9_]+\s+.*",
            r"#define DADA_GPU_HEAVY_[A-Z0-9_]+\s+.*",
        ):
            for m in re.finditer(pat, gpu):
                lines.append(m.group(0))
        gpu_defs = "\n".join(dict.fromkeys(lines))

    # Pull any additional defines referenced by gpu_hot/gpu_burst/gpu_v70
    extra_defs = []
    for tok in set(re.findall(r"\bDADA_GPU_[A-Z0-9_]+\b", gpu_r1_burst + gpu_hot + gpu_burst + gpu_v70)):
        if tok not in gpu_defs:
            m = re.search(rf"^#define {tok}\b[^\n]*", gpu, re.M)
            if m:
                extra_defs.append(m.group(0))
    gpu_defs = gpu_defs + "\n" + "\n".join(extra_defs)

    harness = f"""
#include <assert.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

#define WINDOW_MS 20u
#define DADA_PRIME_DAMP_COOL_DC_W46 750

{idle_base}
{idle_v54}
{idle_w46}
{idle_w22}
{cpu_w22}
{gpu_defs}
{gpu_r1_burst}
{gpu_hot}
{gpu_burst}
{gpu_v70}
{gpu_w22}
{gpu_clamp}

static void
test_cpu_policy_w22(void)
{{
    /* Gate checks */
    assert(dada_game_mode_bridge_active_w22(1, 1u, false, 1, 0u) == true);
    assert(dada_game_mode_bridge_active_w22(1, 2u, false, 0, 1u) == true);
    assert(dada_game_mode_bridge_active_w22(0, 1u, false, 1, 0u) == false); /* master off */
    assert(dada_game_mode_bridge_active_w22(1, 0u, false, 1, 0u) == false); /* no game task */
    assert(dada_game_mode_bridge_active_w22(1, 1u, true,  1, 0u) == false); /* dark screen */
    assert(dada_game_mode_bridge_active_w22(1, 1u, false, 2, 0u) == false); /* Eco respected */
    assert(dada_game_mode_bridge_active_w22(1, 1u, false, 1, 2u) == false); /* hot battery */
    assert(dada_game_mode_bridge_active_w22(1, 1u, false, 1, 3u) == false); /* crit battery */

    /* Effective profile never mutates/downgrades */
    assert(dada_game_mode_eff_profile_w22(0, true) == 1);
    assert(dada_game_mode_eff_profile_w22(1, true) == 1);
    assert(dada_game_mode_eff_profile_w22(2, true) == 2);
    assert(dada_game_mode_eff_profile_w22(0, false) == 0);
    assert(dada_game_mode_eff_profile_w22(2, false) == 2);

    /* Governor cadence locked to 20 ms only when bright + gm */
    assert(dada_game_mode_sleep_ms_w22(100u, false, true) == 20u);
    assert(dada_game_mode_sleep_ms_w22(500u, true,  true) == 500u);
    assert(dada_game_mode_sleep_ms_w22(100u, false, false) == 100u);
    assert(dada_game_mode_sleep_ms_w22(10u,  false, true) == 10u);

    /* Prime ramp damp bypass strictly cool + bright + batt_lvl == 0 */
    assert(dada_game_mode_prime_damp_bypass_w22(true,  false, 650, 0u) == true);
    assert(dada_game_mode_prime_damp_bypass_w22(true,  false, 749, 0u) == true);
    assert(dada_game_mode_prime_damp_bypass_w22(true,  false, 750, 0u) == false);
    assert(dada_game_mode_prime_damp_bypass_w22(true,  false, 650, 1u) == false);
    assert(dada_game_mode_prime_damp_bypass_w22(true,  true,  650, 0u) == false);
    assert(dada_game_mode_prime_damp_bypass_w22(false, false, 650, 0u) == false);

    /* GPU IFPC slumber, CL5 inhibit, quiet-light guard */
    assert(dada_game_mode_bright_gpu_action_w22(2u, true) == 0u);
    assert(dada_game_mode_bright_gpu_action_w22(2u, false) == 2u);
    assert(dada_game_mode_cl5_inhibit_w22(false, true,  false, true) == true);
    assert(dada_game_mode_cl5_inhibit_w22(false, false, false, true) == false);
    assert(dada_game_mode_cl5_inhibit_w22(false, true,  true,  true) == false);
    assert(dada_game_mode_quiet_light_guard_w22(true, true) == false);
    assert(dada_game_mode_quiet_light_guard_w22(true, false) == true);

    printf("PASS test_cpu_policy_w22\\n");
}}

static void
test_gpu_floor_and_cap_bug2_w22(void)
{{
    /* Floor elevation in Game Mode */
    assert(dada_gpu_game_mode_floor_cfg_w22(5u, true) == 7u);   /* 443 -> 607 MHz */
    assert(dada_gpu_game_mode_floor_cfg_w22(0u, true) == 0u);   /* respects explicit disable */
    assert(dada_gpu_game_mode_floor_cfg_w22(9u, true) == 9u);   /* never downgrades higher manual floor */
    assert(dada_gpu_game_mode_floor_cfg_w22(5u, false) == 5u);  /* preserves w21 daily 443 MHz */

    /* Bug #2 fix: cap active_floor to max_idx (e.g. 660 MHz idx 8) */
    assert(dada_gpu_cap_active_floor_w22(9u, 8u) == 8u);
    assert(dada_gpu_cap_active_floor_w22(14u, 8u) == 8u);
    assert(dada_gpu_cap_active_floor_w22(7u, 8u) == 7u);
    assert(dada_gpu_cap_active_floor_w22(14u, 0u) == 14u); /* max_idx==0 uncapped */

    /* Combined with dada_gpu_clamp_speed_index: max_idx=8 NEVER pierced by active_floor=9 or 14 */
    uint32_t capped = dada_gpu_cap_active_floor_w22(9u, 8u);
    assert(dada_gpu_clamp_speed_index(5u, capped, 8u, 0u, 15u) == 8u);
    capped = dada_gpu_cap_active_floor_w22(14u, 8u);
    assert(dada_gpu_clamp_speed_index(10u, capped, 8u, 0u, 15u) == 8u);
    /* Explicit user min_idx=10 still honored above max_idx=8 (pre-existing contract) */
    assert(dada_gpu_clamp_speed_index(5u, 10u, 8u, 0u, 15u) == 10u);
    /* Explicit user lock_idx=11 still honored */
    assert(dada_gpu_clamp_speed_index(5u, 7u, 8u, 11u, 15u) == 11u);

    /* Combined with dada_gpu_active_floor_index_v70: dark/hot still returns 0 even with gm_active=true */
    uint32_t eff_cfg = dada_gpu_game_mode_floor_cfg_w22(5u, true);
    assert(dada_gpu_active_floor_index_v70(eff_cfg, true,  500, 810, 1000000000ull, 999000000ull, 0ull, 0ull, 999000000ull, 0ull, 160u, 14u, 15u) == 0u);
    assert(dada_gpu_active_floor_index_v70(eff_cfg, false, 810, 810, 1000000000ull, 999000000ull, 0ull, 0ull, 999000000ull, 0ull, 160u, 14u, 15u) == 0u);
    assert(dada_gpu_active_floor_index_v70(eff_cfg, false, 500, 810, 1000000000ull, 999000000ull, 0ull, 0ull, 0ull, 0ull, 160u, 14u, 15u) == 7u);

    printf("PASS test_gpu_floor_and_cap_bug2_w22\\n");
}}

static void
test_sched_prime_w22(void)
{{
    const uint64_t pmask = (1ull << 5) | (1ull << 6); /* CPUs 5,6 = Oryon Prime */
    const uint64_t all_idle = 0xffull;
    const uint64_t perf_only = all_idle & ~pmask;
    const uint64_t prime_only = pmask;
    int rr = -1;
    bool gm_p = false, bg_d = false;

    /* Game Mode thread pri=31 (Unity/Unreal worker) routed round-robin to Prime 5,6 */
    assert(hakios_pick_idle_cpu_w22(all_idle, pmask, 31, 1, &rr, false, false, false, true, true, &gm_p, &bg_d) == 5 && gm_p && !bg_d);
    assert(hakios_pick_idle_cpu_w22(all_idle, pmask, 31, 1, &rr, false, false, false, true, true, &gm_p, &bg_d) == 6 && gm_p && !bg_d);
    /* Game Mode thread overrides Perf hint -> Prime, keeps Prime hint (no drain!) */
    assert(hakios_should_override_idle_hint_w22(0, all_idle, pmask, 31, 1, false, false, false, true, true, &bg_d) == true && !bg_d);
    assert(hakios_should_override_idle_hint_w22(5, all_idle, pmask, 31, 1, false, false, false, true, true, &bg_d) == false && !bg_d);
    /* Game Mode thread upmigrates Perf->Prime at AST_QUANTUM */
    assert(hakios_should_migrate_perf_to_prime_w22(0, all_idle, pmask, 31, 1, false, false, true, true) == true);
    assert(hakios_should_migrate_perf_to_prime_w22(5, all_idle, pmask, 31, 1, false, false, true, true) == false);
    /* When both Prime busy, Game Mode thread falls back cleanly to idle Perf */
    assert(hakios_pick_idle_cpu_w22(perf_only, pmask, 31, 1, &rr, false, false, false, true, true, &gm_p, &bg_d) == 0 && !gm_p && !bg_d);

    /* Non-game low/default/housekeeping threads deferred to Perf while Game Mode active */
    assert(hakios_should_override_idle_hint_w22(5, all_idle, pmask, 31, 1, false, false, false, true, false, &bg_d) == true && bg_d);
    assert(hakios_should_override_idle_hint_w22(5, all_idle, pmask, 20, 1, false, false, false, true, false, &bg_d) == true && bg_d);
    assert(hakios_should_override_idle_hint_w22(5, all_idle, pmask, 81, 1, false, false, false, true, false, &bg_d) == true && bg_d);
    assert(hakios_pick_idle_cpu_w22(all_idle, pmask, 31, 1, &rr, false, false, false, true, false, &gm_p, &bg_d) == 0 && !gm_p && bg_d);
    /* Spills to Prime cleanly if all 6 Perf cores busy */
    assert(hakios_pick_idle_cpu_w22(prime_only, pmask, 31, 1, &rr, false, false, false, true, false, &gm_p, &bg_d) == 5 && !gm_p && !bg_d);
    /* Non-game default thread never upmigrates onto Prime */
    assert(hakios_should_migrate_perf_to_prime_w22(0, all_idle, pmask, 31, 1, false, true, true, false) == false);

    /* Non-game UI compositor (pri=47) NOT falsely evicted */
    assert(hakios_should_override_idle_hint_w22(5, all_idle, pmask, 47, 1, false, false, false, true, false, &bg_d) == false && !bg_d);

    /* Dark screen / prime_bias==0 / bridge off -> strictly legacy */
    assert(hakios_should_migrate_perf_to_prime_w22(0, all_idle, pmask, 31, 1, true, false, true, true) == false);
    assert(hakios_should_migrate_perf_to_prime_w22(0, all_idle, pmask, 31, 0, false, false, true, true) == false);
    assert(hakios_should_migrate_perf_to_prime_w22(0, all_idle, pmask, 31, 1, false, false, false, true) == false);
    assert(hakios_pick_idle_cpu_w22(all_idle, pmask, 31, 1, &rr, true, false, false, true, true, &gm_p, &bg_d) == 0 && !gm_p);

    printf("PASS test_sched_prime_w22\\n");
}}

static void
test_task_refcount_sim_w22(void)
{{
    uint32_t active = 0u;
    uint64_t entries = 0ull;
    bool t1 = false, t2 = false;
    /* Helper matching task_set_game_mode_locked transitions */
    #define SET_GM(flag, en) do {{ \\
        bool prev = (flag); \\
        (flag) = (en); \\
        if ((en) && !prev) {{ active++; entries++; }} \\
        else if (!(en) && prev) {{ if (active > 0u) active--; }} \\
    }} while (0)

    SET_GM(t1, true);  assert(active == 1u && entries == 1ull);
    SET_GM(t1, true);  assert(active == 1u && entries == 1ull); /* idempotent */
    SET_GM(t2, true);  assert(active == 2u && entries == 2ull); /* overlap */
    SET_GM(t1, false); assert(active == 1u && entries == 2ull); /* t2 keeps active */
    SET_GM(t1, false); assert(active == 1u && entries == 2ull); /* no underflow */
    SET_GM(t2, false); assert(active == 0u && entries == 2ull); /* clean zero on term */
    /* Simulated spurious extra decrement guard */
    if (active > 0u) active--;
    assert(active == 0u);
    printf("PASS test_task_refcount_sim_w22\\n");
}}

int
main(void)
{{
    test_cpu_policy_w22();
    test_gpu_floor_and_cap_bug2_w22();
    test_sched_prime_w22();
    test_task_refcount_sim_w22();
    printf("ALL_W22_GAMEMODE_HOST_TESTS_PASS\\n");
    return 0;
}}
"""
    compilers = [c for c in ("clang", "gcc") if shutil.which(c)]
    assert compilers, "No host C compiler (clang/gcc) found"
    with tempfile.TemporaryDirectory(dir="/tmp", prefix="w22_gm_") as td:
        src = Path(td) / "test_w22.c"
        exe = Path(td) / "test_w22"
        src.write_text(harness, encoding="utf-8")
        for cc in compilers:
            flags = ["-std=gnu11", "-O2", "-Wall", "-Wextra", "-Werror", "-Wno-unused-function", "-fno-omit-frame-pointer"]
            if cc == "clang":
                flags.append("-fsanitize=address,undefined")
            else:
                probe = subprocess.run(
                    [cc, "-x", "c", "-", "-fsanitize=address,undefined", "-o", str(Path(td) / "probe")],
                    input="int main(void){return 0;}\n", text=True, capture_output=True,
                )
                if probe.returncode == 0:
                    flags.append("-fsanitize=address,undefined")
            subprocess.run([cc, *flags, str(src), "-o", str(exe)], check=True)
            env = dict(os.environ)
            env["UBSAN_OPTIONS"] = "halt_on_error=1:print_stacktrace=1"
            subprocess.run([str(exe)], check=True, env=env)
            san = "ASan+UBSan" if "-fsanitize=address,undefined" in flags else "no-san"
            print(f"PASS {cc} {san} (-Wall -Wextra -Werror)")


def main() -> None:
    static_checks()
    run_c_tests()


if __name__ == "__main__":
    main()
