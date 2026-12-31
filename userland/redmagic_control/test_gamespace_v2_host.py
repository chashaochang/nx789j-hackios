#!/usr/bin/env python3
"""
Host unit test suite for RedMagic Game Space v2 (rw_gamespace_core.h + rw_control_core.h).
Compiles with clang -std=c11 -O1 -g -Wall -Wextra -Werror -fsanitize=address,undefined
and runs with ASAN_OPTIONS=detect_leaks=0 (no -fsanitize=leak on macOS).
"""
import os
import subprocess
import tempfile
from pathlib import Path

WORK_DIR = Path(__file__).resolve().parent

HARNESS_C = r"""
#include <assert.h>
#include <stdio.h>
#include <string.h>
#include "rw_control_core.h"
#include "rw_gamespace_core.h"

static uint64_t pack_evt(uint64_t seq, bool on, bool usable, bool sim, bool init, bool dark) {
    uint64_t flags = 0;
    if (on)     flags |= (1ULL << 0);
    if (usable) flags |= (1ULL << 1);
    if (sim)    flags |= (1ULL << 3);
    if (init)   flags |= (1ULL << 4);
    if (dark)   flags |= (1ULL << 5);
    return (seq << 8) | flags;
}

static void test_config_roundtrip_and_compat(void) {
    rw_gs_cfg_t cfg, parsed;
    char buf[8192];

    /* Defaults */
    rw_gs_cfg_defaults(&cfg);
    assert(cfg.enabled == 1);
    assert(cfg.auto_restore == 1);
    assert(cfg.slider_mode == RW_SLIDER_MODE_MUTE);
    assert(cfg.count == 1u);

    /* Backward compatibility: legacy gamespace.conf without slider_mode */
    const char *legacy =
        "# old config\n"
        "enabled=1\n"
        "auto_restore=0\n"
        "game=com.miHoYo.GenshinImpact|Genshin|1|3|2|80|4|2|4\n";
    assert(rw_gs_cfg_parse(legacy, &parsed));
    assert(parsed.enabled == 1);
    assert(parsed.auto_restore == 0);
    assert(parsed.slider_mode == RW_SLIDER_MODE_MUTE);
    assert(parsed.count == 1u);
    assert(strcmp(parsed.games[0].bundle_id, "com.miHoYo.GenshinImpact") == 0);
    assert(parsed.games[0].perf_mode == RW_PERF_DIABLO);
    assert(parsed.games[0].fs_mode == RW_GS_FS_FULL_ALL);
    assert(parsed.games[0].fs_margin_pt == 4);

    /* Round-trip with slider_mode=1 */
    parsed.slider_mode = RW_SLIDER_MODE_GAMESPACE;
    int len = rw_gs_cfg_format(&parsed, buf, sizeof(buf));
    assert(len > 0 && (size_t)len < sizeof(buf));
    assert(strstr(buf, "slider_mode=1\n") != NULL);

    rw_gs_cfg_t rt;
    assert(rw_gs_cfg_parse(buf, &rt));
    assert(rt.enabled == 1);
    assert(rt.auto_restore == 0);
    assert(rt.slider_mode == RW_SLIDER_MODE_GAMESPACE);
    assert(rt.count == 1u);
    assert(strcmp(rt.games[0].bundle_id, "com.miHoYo.GenshinImpact") == 0);

    /* Clamp invalid slider_mode */
    assert(rw_gs_cfg_parse("enabled=1\nslider_mode=99\n", &rt));
    assert(rt.slider_mode == RW_SLIDER_MODE_MUTE);

    /* Non-destructive effective hardware resolution */
    rw_control_cfg_t daily, eff;
    rw_control_cfg_defaults(&daily);
    daily.perf_mode = RW_PERF_BALANCED;
    daily.fan_policy = RW_FAN_POLICY_OFF;
    daily.rgb_mode = 0;
    rw_control_cfg_t daily_copy = daily;
    rw_gs_resolve_effective_cfg(&daily, &parsed.games[0], &eff);
    assert(memcmp(&daily, &daily_copy, sizeof(daily)) == 0);
    assert(eff.perf_mode == RW_PERF_DIABLO);
    assert(eff.fan_policy == RW_FAN_POLICY_AUTO);
    assert(eff.rgb_mode == 4);

    /* Control config round-trip sanity */
    char cbuf[1024];
    rw_control_cfg_t c2;
    assert(rw_control_cfg_format(&daily, cbuf, sizeof(cbuf)) > 0);
    assert(rw_control_cfg_parse(cbuf, &c2));
    assert(memcmp(&daily, &c2, sizeof(daily)) == 0);
    printf("[PASS] config round-trip & legacy compatibility\n");
}

static void test_w27_dock_validation(void) {
    /* slider_mode: 0/1 */
    assert(rw_gs_valid_slider_mode(0));
    assert(rw_gs_valid_slider_mode(1));
    assert(!rw_gs_valid_slider_mode(-1));
    assert(!rw_gs_valid_slider_mode(2));

    /* bypass: 0/1/2 */
    assert(rw_gs_valid_bypass(0));
    assert(rw_gs_valid_bypass(1));
    assert(rw_gs_valid_bypass(2));
    assert(!rw_gs_valid_bypass(-1));
    assert(!rw_gs_valid_bypass(3));

    /* lowlat: kernel 0=off, 1=force, 2=auto <-> UI 0=off, 1=auto, 2=always */
    assert(rw_gs_valid_lowlat(0));
    assert(rw_gs_valid_lowlat(1));
    assert(rw_gs_valid_lowlat(2));
    assert(!rw_gs_valid_lowlat(-1));
    assert(!rw_gs_valid_lowlat(3));
    assert(rw_gs_lowlat_kernel_to_ui(0) == 0 && rw_gs_lowlat_ui_to_kernel(0) == 0);
    assert(rw_gs_lowlat_kernel_to_ui(2) == 1 && rw_gs_lowlat_ui_to_kernel(1) == 2);
    assert(rw_gs_lowlat_kernel_to_ui(1) == 2 && rw_gs_lowlat_ui_to_kernel(2) == 1);

    /* hz: 60/90/120 */
    assert(rw_gs_valid_hz(60));
    assert(rw_gs_valid_hz(90));
    assert(rw_gs_valid_hz(120));
    assert(!rw_gs_valid_hz(0));
    assert(!rw_gs_valid_hz(30));
    assert(!rw_gs_valid_hz(59));
    assert(!rw_gs_valid_hz(75));
    assert(!rw_gs_valid_hz(144));

    /* hbm: 0/1/2 */
    assert(rw_gs_valid_hbm(0));
    assert(rw_gs_valid_hbm(1));
    assert(rw_gs_valid_hbm(2));
    assert(!rw_gs_valid_hbm(-1));
    assert(!rw_gs_valid_hbm(3));

    /* limit_soc: 0 or 50..100 */
    assert(rw_gs_valid_limit_soc(0));
    assert(rw_gs_valid_limit_soc(50));
    assert(rw_gs_valid_limit_soc(80));
    assert(rw_gs_valid_limit_soc(100));
    assert(!rw_gs_valid_limit_soc(-1));
    assert(!rw_gs_valid_limit_soc(1));
    assert(!rw_gs_valid_limit_soc(49));
    assert(!rw_gs_valid_limit_soc(101));
    printf("[PASS] W27 dock validation helpers\n");
}

static void test_w27_dock_parsers(void) {
    rw_gs_dock_telem_t d;
    rw_gs_dock_init(&d);

    const char *chg =
        "mode=2(game_auto) active=1 rsn=game floor=20 limit_soc=80 th_ctrl=1 th_lvl=2 "
        "fcc_target_ma=0 fcc_live_ma=450 fcc_max_ma=5000 smb139x=1 chg_mode=0 usb_susp=0 scr_on=1";
    assert(rw_gs_parse_chg_stats(chg, &d));
    assert(d.chg_valid);
    assert(d.bypass_mode == 2);
    assert(d.bypass_active == 1);
    assert(d.limit_soc == 80);
    assert(d.fcc_live_ma == 450);

    const char *aud =
        "ll_mode=1 ll_act=1 ll_rsn=game inflight=2 prefill=1 backoff=0 bo_cnt=0";
    assert(rw_gs_parse_audio_w63_stats(aud, &d));
    assert(d.audio_valid);
    assert(d.lowlat_mode == 1);
    assert(d.lowlat_active == 1);

    const char *disp =
        "hz=90 ar_div=2 ar=0x00000000 idle_drop=0 d60=12 d30=3 snap=1 "
        "dim=1(0x28) acl=1(0x01) low_fl=0 dbv=1024 phys=1024 hbm=2 act=1";
    assert(rw_gs_parse_disp_w65_stats(disp, &d));
    assert(d.disp_valid);
    assert(d.panel_hz == 90);
    assert(d.panel_hbm == 2);
    assert(d.hbm_active == 1);

    const char *therm =
        "smooth=1 tier=3/6 blvl=2 batt_dc=372 soc_dc=540 gpu_dc=495 fan=58 prof=1 gbr=2";
    assert(rw_gs_parse_therm_w66_stats(therm, &d));
    assert(d.therm_valid);
    assert(d.therm_smooth == 1);
    assert(d.therm_tier == 3);
    assert(d.therm_batt_dc == 372);
    assert(d.therm_soc_dc == 540);
    assert(d.therm_gpu_dc == 495);
    assert(d.therm_fan_pct == 58);

    /* Malformed inputs */
    assert(!rw_gs_parse_chg_stats("", &d));
    assert(!rw_gs_parse_audio_w63_stats("garbage=xyz", &d));
    assert(!rw_gs_parse_disp_w65_stats("hz=-5 hbm=9", &d));
    assert(!rw_gs_parse_therm_w66_stats(NULL, &d));
    printf("[PASS] W27 dock telemetry parsers (real w27_full formats)\n");
}

static void test_switch_state_machine(void) {
    rw_gs_sw_state_t st;
    uint64_t seq = 0;
    bool on = false, usable = false, init = false, dark = false, sim = false;

    /* Unpack check including panel_dark bit 5 & simulated bit 3 */
    uint64_t w = pack_evt(42ULL, true, true, true, true, true);
    rw_gs_unpack_slider_event(w, &seq, &on, &usable, &init, &dark, &sim);
    assert(seq == 42ULL && on && usable && sim && init && dark);

    /* 1. Silent boot with seq == 0 and switch OFF */
    rw_gs_switch_state_init(&st);
    assert(rw_gs_switch_step(&st, pack_evt(0ULL, false, true, false, true, false), RW_SLIDER_MODE_GAMESPACE, false) == RW_GS_SW_NONE);
    assert(st.initialized && st.last_seq == 0ULL && !st.in_lobby);

    /* 2. Silent boot with seq == 0 and switch ALREADY ON -> MUST NOT fire! */
    rw_gs_switch_state_init(&st);
    assert(rw_gs_switch_step(&st, pack_evt(0ULL, true, true, false, true, false), RW_SLIDER_MODE_GAMESPACE, false) == RW_GS_SW_NONE);
    assert(st.initialized && st.last_seq == 0ULL && !st.in_lobby);

    /* 3. Daemon restart mid-session with seq == 5 and switch ON -> MUST NOT fire! */
    rw_gs_switch_state_init(&st);
    assert(rw_gs_switch_step(&st, pack_evt(5ULL, true, true, false, true, false), RW_SLIDER_MODE_GAMESPACE, false) == RW_GS_SW_NONE);
    assert(st.initialized && st.last_seq == 5ULL && !st.in_lobby);

    /* 4. Normal ON -> idle -> OFF -> idle cycle */
    rw_gs_switch_state_init(&st);
    assert(rw_gs_switch_step(&st, pack_evt(0ULL, false, true, false, true, false), RW_SLIDER_MODE_GAMESPACE, false) == RW_GS_SW_NONE);
    assert(rw_gs_switch_step(&st, pack_evt(1ULL, true, true, false, true, false), RW_SLIDER_MODE_GAMESPACE, false) == RW_GS_SW_ENTER);
    assert(st.in_lobby);
    assert(rw_gs_switch_step(&st, pack_evt(1ULL, true, true, false, true, false), RW_SLIDER_MODE_GAMESPACE, false) == RW_GS_SW_NONE);
    assert(rw_gs_switch_step(&st, pack_evt(2ULL, false, true, false, true, false), RW_SLIDER_MODE_GAMESPACE, false) == RW_GS_SW_EXIT);
    assert(!st.in_lobby);
    assert(rw_gs_switch_step(&st, pack_evt(2ULL, false, true, false, true, false), RW_SLIDER_MODE_GAMESPACE, false) == RW_GS_SW_NONE);

    /* 5. slider_mode == 0 (iOS Mute): never enters; no stale replay when re-enabled */
    assert(rw_gs_switch_step(&st, pack_evt(3ULL, true, true, false, true, false), RW_SLIDER_MODE_MUTE, false) == RW_GS_SW_NONE);
    assert(!st.in_lobby && st.last_seq == 3ULL);
    assert(rw_gs_switch_step(&st, pack_evt(3ULL, true, true, false, true, false), RW_SLIDER_MODE_GAMESPACE, false) == RW_GS_SW_NONE);
    assert(rw_gs_switch_step(&st, pack_evt(4ULL, false, true, false, true, false), RW_SLIDER_MODE_GAMESPACE, false) == RW_GS_SW_NONE);
    assert(rw_gs_switch_step(&st, pack_evt(5ULL, true, true, false, true, false), RW_SLIDER_MODE_GAMESPACE, false) == RW_GS_SW_ENTER);
    assert(st.in_lobby);

    /* 6. Kill-switch disabled: blocks new ENTER, still cleanly allows EXIT when in_lobby */
    assert(rw_gs_switch_step(&st, pack_evt(6ULL, false, true, false, true, false), RW_SLIDER_MODE_GAMESPACE, true) == RW_GS_SW_EXIT);
    assert(!st.in_lobby);
    assert(rw_gs_switch_step(&st, pack_evt(7ULL, true, true, false, true, false), RW_SLIDER_MODE_GAMESPACE, true) == RW_GS_SW_NONE);
    assert(!st.in_lobby);

    /* 7. hw.nx789j_gamespace_switch & seq == 0 drop-back safety */
    assert(rw_gs_switch_step(&st, pack_evt(0ULL, true, true, false, false, false), RW_SLIDER_MODE_GAMESPACE, false) == RW_GS_SW_NONE);
    assert(!st.in_lobby);

    printf("[PASS] physical red switch state machine & silent boot\n");
}

static void test_landscape_insets_and_transition(void) {
    double t, l, b, r;
    rw_gs_transform_landscape_insets(0, 59, 21, 59, RW_GS_FS_LANDSCAPE_KEEP_BOTTOM, 4, &t, &l, &b, &r);
    assert(t == 0 && l == 4 && b == 21 && r == 4);
    rw_gs_transform_landscape_insets(10, 59, 21, 59, RW_GS_FS_FULL_ALL, 0, &t, &l, &b, &r);
    assert(t == 0 && l == 0 && b == 0 && r == 0);

    rw_gs_cfg_t cfg;
    rw_gs_cfg_defaults(&cfg);
    int idx = -1;
    assert(rw_gs_eval_transition(&cfg, false, false, false, "com.tencent.smoba", NULL, 1, 0, &idx) == RW_GS_ACT_ENTER);
    assert(idx == 0);
    assert(rw_gs_eval_transition(&cfg, false, false, false, "com.tencent.smoba", "com.tencent.smoba", 1, 1, &idx) == RW_GS_ACT_NONE);
    assert(rw_gs_eval_transition(&cfg, false, true, false, "com.tencent.smoba", "com.tencent.smoba", 1, 1, &idx) == RW_GS_ACT_EXIT);
    printf("[PASS] landscape safe-area & transition invariants\n");
}

static void test_w73_game_pace(void) {
    assert(rw_gs_valid_game_pace(0));
    assert(rw_gs_valid_game_pace(1));
    assert(!rw_gs_valid_game_pace(-1));
    assert(!rw_gs_valid_game_pace(2));

    rw_gs_dock_telem_t d;
    rw_gs_dock_init(&d);
    assert(d.game_pace_en == 1 && !d.game_pace_valid);

    const char *live = "en=1 cap_idx=8 cap_mhz=660 band=60 fps=60.1 wait_us=4200 gema=520 ddr_ib=0x2000 batt_dc=420 tier=3/6 ddr_saved=1184 cpu_saved=42 rel=3";
    assert(rw_gs_parse_game_pace_w73_stats(live, &d));
    assert(d.game_pace_valid && d.game_pace_en == 1 && d.game_pace_band == 60);
    assert(d.game_pace_cap_mhz == 660 && d.game_pace_ddr_saved == 1184ULL);

    assert(rw_gs_parse_game_pace_w73_stats("en=0 band=0 cap_mhz=0 ddr_saved=0", &d));
    assert(d.game_pace_en == 0 && d.game_pace_band == 0 && d.game_pace_cap_mhz == 0 && d.game_pace_ddr_saved == 0ULL);

    assert(!rw_gs_parse_game_pace_w73_stats("garbage=abc en=99 ddr_saved=xyz", &d));
    assert(!d.game_pace_valid);
    printf("[PASS] Wave-73 game_pace validator & telemetry parser\n");
}

int main(void) {
    test_config_roundtrip_and_compat();
    test_w27_dock_validation();
    test_w27_dock_parsers();
    test_w73_game_pace();
    test_switch_state_machine();
    test_landscape_insets_and_transition();
    printf("GAMESPACE_V2_HOST_TESTS_ALL_PASS\n");
    return 0;
}
"""


def main():
    with tempfile.TemporaryDirectory() as td:
        src = Path(td) / "harness.c"
        exe = Path(td) / "harness"
        src.write_text(HARNESS_C, encoding="utf-8")
        cmd = [
            "clang", "-std=c11", "-O1", "-g",
            "-Wall", "-Wextra", "-Werror",
            "-fsanitize=address,undefined",
            "-fno-omit-frame-pointer",
            f"-I{WORK_DIR}",
            str(src), "-o", str(exe),
        ]
        print("Compiling:", " ".join(cmd))
        subprocess.run(cmd, check=True)
        env = os.environ.copy()
        env["ASAN_OPTIONS"] = "detect_leaks=0"
        res = subprocess.run([str(exe)], env=env, check=True, text=True, capture_output=True)
        print(res.stdout, end="")
        if res.stderr:
            print(res.stderr, end="")


if __name__ == "__main__":
    main()
