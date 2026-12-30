#!/usr/bin/env python3
"""
Host unit test suite for userland/redmagic_control/rw_control_core.h.
Compiles with clang -std=c11 -O1 -g -Wall -Wextra -Werror -fsanitize=address,leak,undefined
and verifies config defaults/clamping/round-trip, A2 smart scene auto-link truth table,
A3 boot-safe fallback rules, and exact parsing of real captured NX789J sysctl outputs.
"""
import subprocess
import sys
import tempfile
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
INC_DIR = REPO / "userland/redmagic_control"

HARNESS_C = r"""
#include <assert.h>
#include <stdio.h>
#include <string.h>
#include "rw_control_core.h"

int main(void) {
    rw_control_cfg_t cfg, out;
    rw_control_telem_t t;
    char buf[1024];
    bool should_apply = false;

    /* 1. Defaults + clamp */
    rw_control_cfg_defaults(&cfg);
    assert(cfg.perf_mode == RW_PERF_BALANCED && cfg.perf_mode == 1);
    assert(cfg.link_fan == 1 && cfg.link_rgb == 1 && cfg.diablo_fan_max == 0);
    assert(cfg.boot_restore == 1 && cfg.boot_safe_perf == 1);
    assert(cfg.fan_manual_duty == 75 && cfg.rgb_imax == 9 && cfg.rgb_zones == 7);

    cfg.perf_mode = 99;
    cfg.fan_policy = -5;
    cfg.fan_manual_duty = 10;
    cfg.rgb_mode = 9;
    cfg.rgb_color = 0xAA112233u;
    cfg.rgb_bright = 999;
    cfg.rgb_zones = 255;
    cfg.rgb_imax = 20;
    rw_control_cfg_clamp(&cfg);
    assert(cfg.perf_mode == RW_PERF_DIABLO);
    assert(cfg.fan_policy == RW_FAN_POLICY_OFF);
    assert(cfg.fan_manual_duty == 35);
    assert(cfg.rgb_mode == 5);
    assert(cfg.rgb_color == 0x00112233u);
    assert(cfg.rgb_bright == 255);
    assert(cfg.rgb_zones == 7);
    assert(cfg.rgb_imax == 12);
    cfg.perf_mode = -99;
    rw_control_cfg_clamp(&cfg);
    assert(cfg.perf_mode == RW_PERF_ECO && cfg.perf_mode == 0);

    /* 2. Format/parse round-trip + malformed tolerance */
    rw_control_cfg_defaults(&cfg);
    cfg.perf_mode = RW_PERF_RISE;
    cfg.fan_policy = RW_FAN_POLICY_MANUAL;
    cfg.fan_manual_duty = 88;
    cfg.rgb_mode = 3;
    cfg.rgb_color = 0x00e5ffu;
    cfg.rgb_bright = 180;
    cfg.rgb_zones = 6;
    cfg.rgb_imax = 11;
    cfg.diablo_fan_max = 1;
    int n = rw_control_cfg_format(&cfg, buf, sizeof(buf));
    assert(n > 0 && (size_t)n < sizeof(buf));
    assert(rw_control_cfg_parse(buf, &out));
    assert(memcmp(&cfg, &out, sizeof(cfg)) == 0);

    assert(!rw_control_cfg_parse("# comment only\nbadline\n=noname\n", &out));
    assert(out.perf_mode == RW_PERF_BALANCED);
    assert(rw_control_cfg_parse("perf_mode=2\nrgb_color=00FFAA\nunknown=123\nrgb_bright=999\n", &out));
    assert(out.perf_mode == RW_PERF_RISE && out.rgb_color == 0x00FFAAu && out.rgb_bright == 255);

    /* 3. Official 4-tier scene parse + A2 preset truth table */
    {
        rw_perf_mode_t parsed;
        assert(rw_control_parse_scene("eco", &parsed) && parsed == RW_PERF_ECO);
        assert(rw_control_parse_scene("balanced", &parsed) && parsed == RW_PERF_BALANCED);
        assert(rw_control_parse_scene("balance", &parsed) && parsed == RW_PERF_BALANCED);
        assert(rw_control_parse_scene("rise", &parsed) && parsed == RW_PERF_RISE);
        assert(rw_control_parse_scene("gaming", &parsed) && parsed == RW_PERF_RISE);
        assert(rw_control_parse_scene("diablo", &parsed) && parsed == RW_PERF_DIABLO);
        assert(rw_control_parse_scene("beyond", &parsed) && parsed == RW_PERF_DIABLO);
        assert(!rw_control_parse_scene("perf", &parsed));
        assert(strcmp(rw_control_scene_cli_name(RW_PERF_ECO), "eco") == 0);
        assert(strcmp(rw_control_scene_cli_name(RW_PERF_BALANCED), "balanced") == 0);
        assert(strcmp(rw_control_scene_cli_name(RW_PERF_RISE), "rise") == 0);
        assert(strcmp(rw_control_scene_cli_name(RW_PERF_DIABLO), "diablo") == 0);
    }

    rw_control_cfg_defaults(&cfg);
    cfg.rgb_mode = 1;
    cfg.rgb_bright = 150;
    rw_control_apply_scene_preset(&cfg, RW_PERF_ECO);
    assert(cfg.perf_mode == RW_PERF_ECO && cfg.fan_policy == RW_FAN_POLICY_OFF && cfg.rgb_mode == 0);

    rw_control_apply_scene_preset(&cfg, RW_PERF_BALANCED);
    assert(cfg.perf_mode == RW_PERF_BALANCED && cfg.fan_policy == RW_FAN_POLICY_OFF && cfg.rgb_mode == 0);

    rw_control_apply_scene_preset(&cfg, RW_PERF_RISE);
    assert(cfg.perf_mode == RW_PERF_RISE && cfg.fan_policy == RW_FAN_POLICY_AUTO && cfg.rgb_mode == 4);

    rw_control_apply_scene_preset(&cfg, RW_PERF_DIABLO);
    assert(cfg.perf_mode == RW_PERF_DIABLO && cfg.fan_policy == RW_FAN_POLICY_AUTO);
    assert(cfg.rgb_mode == 4 && cfg.rgb_bright == 220);

    cfg.diablo_fan_max = 1;
    rw_control_apply_scene_preset(&cfg, RW_PERF_DIABLO);
    assert(cfg.fan_policy == RW_FAN_POLICY_MANUAL && cfg.fan_manual_duty == 100);

    rw_control_apply_scene_preset(&cfg, RW_PERF_BALANCED);
    assert(cfg.perf_mode == RW_PERF_BALANCED && cfg.fan_policy == RW_FAN_POLICY_OFF && cfg.rgb_mode == 0);

    /* Link flags disabled preserve user settings */
    rw_control_cfg_defaults(&cfg);
    cfg.link_fan = 0;
    cfg.link_rgb = 0;
    cfg.fan_policy = RW_FAN_POLICY_MANUAL;
    cfg.fan_manual_duty = 60;
    cfg.rgb_mode = 5;
    rw_control_apply_scene_preset(&cfg, RW_PERF_DIABLO);
    assert(cfg.perf_mode == RW_PERF_DIABLO && cfg.fan_policy == RW_FAN_POLICY_MANUAL && cfg.fan_manual_duty == 60);
    assert(cfg.rgb_mode == 5);

    /* 4. A3 cold-boot restore safe fallback */
    rw_control_cfg_defaults(&cfg);
    cfg.perf_mode = RW_PERF_DIABLO;
    cfg.diablo_fan_max = 1;
    cfg.fan_policy = RW_FAN_POLICY_MANUAL;
    cfg.fan_manual_duty = 100;
    cfg.rgb_mode = 3;
    cfg.boot_restore = 1;
    cfg.boot_safe_perf = 1;
    rw_control_resolve_boot_cfg(&cfg, &out, &should_apply);
    assert(should_apply && out.perf_mode == RW_PERF_BALANCED);
    assert(out.fan_policy == RW_FAN_POLICY_AUTO && out.rgb_mode == 3);

    cfg.boot_safe_perf = 0;
    rw_control_resolve_boot_cfg(&cfg, &out, &should_apply);
    assert(should_apply && out.perf_mode == RW_PERF_DIABLO && out.fan_policy == RW_FAN_POLICY_MANUAL);

    cfg.boot_restore = 0;
    rw_control_resolve_boot_cfg(&cfg, &out, &should_apply);
    assert(!should_apply);

    /* 5. Exact live NX789J sysctl string parsing + daily vs in-game 4-tier schedule mapping */
    {
        int cp = -1, pb = -1, gm = -1, ge = -1, bs = -1, pk = -1, prk = -1;
        int gmax = -1, ptbo = -1, ddrp = -1;
        /* Daily desktop (in_game = false) */
        rw_control_scene_hw_params(RW_PERF_ECO, &cp, &pb, &gm);
        rw_control_scene_gov_params(RW_PERF_ECO, &ge, &bs);
        rw_control_scene_cpu_caps(RW_PERF_ECO, &pk, &prk);
        rw_control_scene_power_caps(RW_PERF_ECO, &gmax, &ptbo, &ddrp);
        assert(cp == 1 && pb == 0 && gm == 0 && ge == 2 && bs == 2 && pk == 2016000 && prk == 1958400);
        assert(gmax == 570 && ptbo == 0 && ddrp == 0x2000);

        rw_control_scene_hw_params(RW_PERF_BALANCED, &cp, &pb, &gm);
        rw_control_scene_gov_params(RW_PERF_BALANCED, &ge, &bs);
        rw_control_scene_cpu_caps(RW_PERF_BALANCED, &pk, &prk);
        rw_control_scene_power_caps(RW_PERF_BALANCED, &gmax, &ptbo, &ddrp);
        assert(cp == 1 && pb == 1 && gm == 0 && ge == 1 && bs == 2 && pk == 0 && prk == 0);
        assert(gmax == 0 && ptbo == 1 && ddrp == 0x3fff);

        rw_control_scene_hw_params(RW_PERF_RISE, &cp, &pb, &gm);
        rw_control_scene_gov_params(RW_PERF_RISE, &ge, &bs);
        rw_control_scene_cpu_caps(RW_PERF_RISE, &pk, &prk);
        rw_control_scene_power_caps(RW_PERF_RISE, &gmax, &ptbo, &ddrp);
        assert(cp == 1 && pb == 2 && gm == 0 && ge == 0 && bs == 2 && pk == 0 && prk == 0);
        assert(gmax == 0 && ptbo == 1 && ddrp == 0x3fff);

        rw_control_scene_hw_params(RW_PERF_DIABLO, &cp, &pb, &gm);
        rw_control_scene_gov_params(RW_PERF_DIABLO, &ge, &bs);
        rw_control_scene_cpu_caps(RW_PERF_DIABLO, &pk, &prk);
        rw_control_scene_power_caps(RW_PERF_DIABLO, &gmax, &ptbo, &ddrp);
        assert(cp == 2 && pb == 2 && gm == 734 && ge == 0 && bs == 0 && pk == 0 && prk == 0);
        assert(gmax == 0 && ptbo == 1 && ddrp == 0x3fff);

        /* In-game sustained thermal ceilings (in_game = true) */
        rw_control_scene_profile_params(RW_PERF_ECO, true, &cp, &pb, &gm, &ge, &bs, &pk, &prk, &gmax, &ptbo, &ddrp);
        assert(cp == 1 && pb == 0 && gm == 0 && ge == 2 && bs == 2 && pk == 2016000 && prk == 1958400);
        assert(gmax == 570 && ptbo == 0 && ddrp == 0x2000);

        rw_control_scene_profile_params(RW_PERF_BALANCED, true, &cp, &pb, &gm, &ge, &bs, &pk, &prk, &gmax, &ptbo, &ddrp);
        assert(cp == 1 && pb == 1 && gm == 0 && ge == 1 && bs == 2 && pk == 2400000 && prk == 2649600);
        assert(gmax == 660 && ptbo == 0 && ddrp == 0x2000);

        rw_control_scene_profile_params(RW_PERF_RISE, true, &cp, &pb, &gm, &ge, &bs, &pk, &prk, &gmax, &ptbo, &ddrp);
        assert(cp == 1 && pb == 1 && gm == 0 && ge == 1 && bs == 2 && pk == 3072000 && prk == 3513600);
        assert(gmax == 832 && ptbo == 0 && ddrp == 0x2000);

        rw_control_scene_profile_params(RW_PERF_DIABLO, true, &cp, &pb, &gm, &ge, &bs, &pk, &prk, &gmax, &ptbo, &ddrp);
        assert(cp == 2 && pb == 2 && gm == 734 && ge == 0 && bs == 0 && pk == 0 && prk == 0);
        assert(gmax == 0 && ptbo == 1 && ddrp == 0x3fff);
    }

    memset(&t, 0, sizeof(t));
    const char *cpu_s = "gov=1 profile=1 perf_khz=384000/1785600 busy0=4% prime_khz=1017600/1958400 busy1=12% gpu_mhz=342/1100 gbusy=0% soc_dc=330 gpu_dc=330 pbias=1 batt_dc=270 gov_eff=1 bslumb=2/59";
    const char *gpu_s = "ready=1 cur_mhz=160 idx=1/14 max_mhz=1100 bus=0 min_mhz=607 max_cap_mhz=660 lock_mhz=0";
    const char *fan_s = "ready=1 broken=0 duty=55 target=0 auto=2 auto_duty=55 running=1 dark_pause=0 rpm=13420 batt_dc=270 soc_dc=330 want=55 chgr=0 stall=0 degraded=0 spin_min=7 lowbatt=0 batt_soc=52";
    const char *rgb_s = "ready=1 broken=0 chip=0x27 rev=0x76 active=1 dark_pause=0 mode=4 color=0x00ffff bright=180 zones=7 imax=9 r02=0x01 r04=0x07 r0b=0x0e g173=1 applies=21 errs=0 resets=1 i2c_err=0 g173_cfg=0x1a83";

    assert(rw_control_parse_cpu_stats(cpu_s, &t));
    assert(t.cpu_profile == 1 && t.perf_cur_khz == 384000 && t.perf_max_khz == 1785600);
    assert(t.prime_cur_khz == 1017600 && t.prime_max_khz == 1958400);
    assert(t.busy0_pct == 4 && t.busy1_pct == 12 && t.soc_dc == 330 && t.batt_dc == 270);
    assert(t.gov_eff == 1 && t.gpu_bright_slumber == 2);
    assert(rw_control_classify_live_perf(&t) == RW_PERF_BALANCED);

    /* 1. eco */
    t.gov_eff = 2; t.prime_bias = 0; t.gpu_cap_mhz = 570;
    assert(rw_control_classify_live_perf(&t) == RW_PERF_ECO);
    /* 2. daily balanced (uncapped burst headroom) */
    t.cpu_profile = 1; t.gov_eff = 1; t.prime_bias = 1;
    t.perf_max_khz = 3072000; t.prime_max_khz = 3532800; t.gpu_min_mhz = 0; t.gpu_cap_mhz = 0; t.gpu_bright_slumber = 2;
    assert(rw_control_classify_live_perf(&t) == RW_PERF_BALANCED);
    /* 3. game balanced (capped thermal envelope) */
    t.perf_max_khz = 2400000; t.prime_max_khz = 2649600; t.gpu_cap_mhz = 660;
    assert(rw_control_classify_live_perf(&t) == RW_PERF_BALANCED);
    /* 4. daily rise (gov_eff=0, prime_bias=2) */
    t.gov_eff = 0; t.prime_bias = 2;
    t.perf_max_khz = 3072000; t.prime_max_khz = 3532800; t.gpu_cap_mhz = 0;
    assert(rw_control_classify_live_perf(&t) == RW_PERF_RISE);
    /* 5. game rise (gov_eff=1, prime_bias=1, gpu_cap=832) */
    t.gov_eff = 1; t.prime_bias = 1;
    t.perf_max_khz = 3072000; t.prime_max_khz = 3513600; t.gpu_cap_mhz = 832;
    assert(rw_control_classify_live_perf(&t) == RW_PERF_RISE);
    /* 6. diablo */
    t.cpu_profile = 2; t.gpu_min_mhz = 0; t.gpu_bright_slumber = 2;
    assert(rw_control_classify_live_perf(&t) == RW_PERF_RISE);
    t.gpu_min_mhz = 734; t.gpu_bright_slumber = 0;
    assert(rw_control_classify_live_perf(&t) == RW_PERF_DIABLO);
    t.cpu_profile = 0;
    assert(rw_control_classify_live_perf(&t) == RW_PERF_ECO);
    /* Synthetic string without gov_eff/bslumb falls back cleanly */
    memset(&t, 0, sizeof(t));
    assert(rw_control_parse_cpu_stats("profile=1 perf_khz=384000/3072000 pbias=1", &t));
    assert(t.gov_eff == 1 && t.gpu_bright_slumber == 2 && rw_control_classify_live_perf(&t) == RW_PERF_BALANCED);

    assert(rw_control_parse_gpu_stats(gpu_s, &t));
    assert(t.gpu_cur_mhz == 160 && t.gpu_min_mhz == 607 && t.gpu_max_mhz == 1100 && t.gpu_cap_mhz == 660 && t.gpu_lock_mhz == 0);

    assert(rw_control_parse_fan_stats(fan_s, &t));
    assert(t.fan_ready && !t.fan_broken && t.fan_running && t.fan_duty == 55 && t.fan_want == 55);
    assert(t.fan_auto == 2 && t.fan_rpm == 13420 && t.fan_batt_soc == 52 && t.fan_spin_min == 7);
    assert(rw_control_classify_live_fan(&t) == RW_FAN_POLICY_AUTO);

    assert(rw_control_parse_rgb_stats(rgb_s, &t));
    assert(t.rgb_ready && !t.rgb_broken && t.rgb_active && !t.rgb_dark_pause);
    assert(t.rgb_chip == 0x27 && t.rgb_rev == 0x76 && t.rgb_mode == 4);
    assert(t.rgb_color == 0x00ffffu && t.rgb_bright == 180 && t.rgb_zones == 7 && t.rgb_imax == 9 && t.rgb_errs == 0);

    printf("ALL_REDMAGIC_CONTROL_HOST_TESTS_PASSED\n");
    return 0;
}
"""


def main():
    with tempfile.TemporaryDirectory(prefix="rmctl_host_test_") as td:
        tp = Path(td)
        hp = tp / "harness.c"
        hp.write_text(HARNESS_C, encoding="utf-8")
        bin_p = tp / "test_rmctl"
        cmd = [
            "clang",
            "-std=c11",
            "-O1",
            "-g",
            "-Wall",
            "-Wextra",
            "-Werror",
            "-fsanitize=address,undefined" if sys.platform == "darwin" else "-fsanitize=address,leak,undefined",
            f"-I{INC_DIR}",
            str(hp),
            "-o",
            str(bin_p),
        ]
        print("+", " ".join(cmd), flush=True)
        subprocess.run(cmd, check=True)
        subprocess.run([str(bin_p)], check=True)


if __name__ == "__main__":
    main()
