#!/usr/bin/env python3
"""
Dual-compiler (clang ASan+LSan+UBSan -Werror & gcc -O2 -Werror) host unit & fuzz
test suite for NX789J RedMagic Game Space v1 (userland/redmagic_control/rw_gamespace_core.h).
Also enforces static invariants across Game Space files:
  - Pure LF (CR=0)
  - ZERO PrivateFrameworks static references
  - rw_gamectl.c gs-enter / gs-exit branches NEVER call save_cfg(
  - RedMagicControl.m _spawnCtlBlocking: cap >= 10 args (gs-set passes 10 args)
  - RedwoodDisplayAlign.m zero NSTimer / dispatch_source_set_timer
"""
from __future__ import annotations

import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

REPO = Path(__file__).resolve().parents[2]
RMCTL = REPO / "userland/redmagic_control"
DA = REPO / "userland/display_align"

STATIC_FILES = [
    RMCTL / "rw_gamespace_core.h",
    RMCTL / "rw_gamectl.c",
    RMCTL / "RedMagicControl.m",
    DA / "RedwoodDisplayAlign.m",
    REPO / "scripts/userland/build_display_align_loh.py",
    Path(__file__).resolve(),
]


def strip_c_comments(src: str) -> str:
    s = re.sub(r"/\*.*?\*/", "", src, flags=re.S)
    return re.sub(r"//.*", "", s)


def test_static_invariants() -> None:
    for p in STATIC_FILES:
        assert p.is_file(), f"Missing file: {p}"
        assert b"\r" not in p.read_bytes(), f"CR byte in {p}"

    for p in (RMCTL / "rw_gamespace_core.h", RMCTL / "rw_gamectl.c", RMCTL / "RedMagicControl.m", DA / "RedwoodDisplayAlign.m"):
        nc = strip_c_comments(p.read_text(encoding="utf-8"))
        assert "PrivateFrameworks" not in nc, f"PrivateFrameworks found in {p.name}"

    da_nc = strip_c_comments((DA / "RedwoodDisplayAlign.m").read_text(encoding="utf-8"))
    for forbidden in ("NSTimer", "dispatch_source_set_timer"):
        assert forbidden not in da_nc, f"Forbidden timer {forbidden} in RedwoodDisplayAlign.m"
    assert "notify_get_state(g_gs_blank_tok" in da_nc, "Missing initial blank notify_get_state"
    assert "notify_get_state(g_gs_lock_tok" in da_nc, "Missing initial lock notify_get_state"
    assert "UISceneDidActivateNotification" in da_nc, "Missing UISceneDidActivateNotification observer"

    ctl_src = strip_c_comments((RMCTL / "rw_gamectl.c").read_text(encoding="utf-8"))
    for cmd_name in ("gs-enter", "gs-exit"):
        needle = f'strcmp(argv[1], "{cmd_name}")'
        idx = ctl_src.find(needle)
        assert idx >= 0, f"Missing {cmd_name} handler in rw_gamectl.c"
        nxt = ctl_src.find('if (strcmp(argv[1], "', idx + len(needle))
        branch = ctl_src[idx:nxt if nxt > idx else len(ctl_src)]
        assert "save_cfg(" not in branch, f"{cmd_name} MUST NOT call save_cfg()!"

    app_nc = strip_c_comments((RMCTL / "RedMagicControl.m").read_text(encoding="utf-8"))
    m = re.search(r"if\s*\(\s*count\s*>\s*(\d+)\s*\)\s*return\s+EINVAL;", app_nc)
    assert m is not None and int(m.group(1)) >= 10, "RedMagicControl.m _spawnCtlBlocking: cap must be >= 10"
    assert "UITabBarAppearance" not in app_nc, "Do NOT override UITabBarAppearance on iOS 26!"
    assert "rw_gamespace_core.h" in app_nc, "RedMagicControl.m must include rw_gamespace_core.h"
    print("  [1/3] Static LF=0, 0 PrivateFrameworks, non-destructive gs-enter/exit, arg cap PASS")


HARNESS_C = r"""
#include <assert.h>
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "rw_gamespace_core.h"

static void
test_defaults_and_validation(void)
{
	rw_gs_cfg_t cfg;
	rw_gs_cfg_defaults(&cfg);
	assert(cfg.enabled == 1 && cfg.auto_restore == 1 && cfg.count == 1u);
	assert(strcmp(cfg.games[0].bundle_id, "com.tencent.smoba") == 0);
	assert(strcmp(cfg.games[0].display_name, "\xe7\x8e\x8b\xe8\x80\x85\xe8\x8d\xa3\xe8\x80\x80") == 0);
	assert(cfg.games[0].enabled == 1);
	assert(cfg.games[0].perf_mode == RW_PERF_RISE);
	assert(cfg.games[0].fan_policy == RW_FAN_POLICY_AUTO);
	assert(cfg.games[0].rgb_mode == 4);
	assert(cfg.games[0].fs_mode == RW_GS_FS_LANDSCAPE_KEEP_BOTTOM);
	assert(cfg.games[0].fs_margin_pt == 0);

	assert(rw_gs_valid_bundle_id("com.tencent.smoba"));
	assert(rw_gs_valid_bundle_id("com.example.my-game_2"));
	assert(!rw_gs_valid_bundle_id(NULL));
	assert(!rw_gs_valid_bundle_id(""));
	assert(!rw_gs_valid_bundle_id("nodot"));
	assert(!rw_gs_valid_bundle_id(".leading.dot"));
	assert(!rw_gs_valid_bundle_id("trailing.dot."));
	assert(!rw_gs_valid_bundle_id("double..dot"));
	assert(!rw_gs_valid_bundle_id("bad|pipe.id"));
	assert(!rw_gs_valid_bundle_id("bad space.id"));
	assert(!rw_gs_valid_bundle_id("bad/slash.id"));
	char long_bid[RW_GS_BID_MAX + 8];
	memset(long_bid, 'a', sizeof(long_bid) - 1);
	long_bid[3] = '.';
	long_bid[sizeof(long_bid) - 1] = '\0';
	assert(!rw_gs_valid_bundle_id(long_bid));

	/* Name sanitization strips pipes/newlines and prevents truncated UTF-8 tails */
	char cleaned[16];
	rw_gs_sanitize_name("  A|B\nC\tD  ", cleaned, sizeof(cleaned));
	assert(strcmp(cleaned, "A B C D") == 0);

	char utf_out[10];
	/* 4x 3-byte UTF-8 CJK chars (12 bytes) into 10-byte buffer -> must stop cleanly at char boundary (9 bytes max) */
	rw_gs_sanitize_name("\xe7\x8e\x8b\xe8\x80\x85\xe8\x8d\xa3\xe8\x80\x80", utf_out, sizeof(utf_out));
	size_t ulen = strlen(utf_out);
	assert(ulen == 9u);
	assert(strcmp(utf_out, "\xe7\x8e\x8b\xe8\x80\x85\xe8\x8d\xa3") == 0);
}

static void
test_upsert_remove_and_roundtrip(void)
{
	rw_gs_cfg_t cfg, parsed;
	rw_gs_game_t g;
	char buf[8192];

	rw_gs_cfg_empty(&cfg);
	for (size_t i = 0u; i < RW_GS_MAX_GAMES; i++) {
		memset(&g, 0, sizeof(g));
		snprintf(g.bundle_id, sizeof(g.bundle_id), "com.test.g%zu", i);
		snprintf(g.display_name, sizeof(g.display_name), "Game|%zu", i);
		g.enabled = (int)(i & 1u);
		g.perf_mode = 99;     /* clamp -> RW_PERF_DIABLO */
		g.fan_policy = -9;    /* clamp -> -1 */
		g.fan_duty = 10;      /* clamp -> 35 */
		g.rgb_mode = 42;      /* clamp -> 5 */
		g.fs_mode = 77;       /* clamp -> 2 */
		g.fs_margin_pt = 999; /* clamp -> 24 */
		assert(rw_gs_cfg_upsert(&cfg, &g));
	}
	assert(cfg.count == RW_GS_MAX_GAMES);
	assert(cfg.games[0].perf_mode == RW_PERF_DIABLO);
	assert(cfg.games[0].fan_policy == -1);
	assert(cfg.games[0].fan_duty == RW_FAN_DUTY_MIN_RUN);
	assert(cfg.games[0].rgb_mode == 5);
	assert(cfg.games[0].fs_mode == RW_GS_FS_FULL_ALL);
	assert(cfg.games[0].fs_margin_pt == RW_GS_FS_MARGIN_MAX);
	assert(strcmp(cfg.games[0].display_name, "Game 0") == 0);

	/* 33rd unique fails; updating existing succeeds */
	snprintf(g.bundle_id, sizeof(g.bundle_id), "com.test.overflow");
	assert(!rw_gs_cfg_upsert(&cfg, &g));
	snprintf(g.bundle_id, sizeof(g.bundle_id), "com.test.g5");
	g.perf_mode = RW_PERF_ECO;
	assert(rw_gs_cfg_upsert(&cfg, &g));
	assert(cfg.games[5].perf_mode == RW_PERF_ECO);

	int n = rw_gs_cfg_format(&cfg, buf, sizeof(buf));
	assert(n > 0 && (size_t)n < sizeof(buf));
	assert(rw_gs_cfg_parse(buf, &parsed));
	assert(parsed.count == RW_GS_MAX_GAMES);
	assert(memcmp(&cfg, &parsed, sizeof(cfg)) == 0);

	assert(rw_gs_cfg_remove(&parsed, "com.test.g5"));
	assert(parsed.count == RW_GS_MAX_GAMES - 1u);
	assert(rw_gs_cfg_find(&parsed, "com.test.g5") < 0);
	assert(!rw_gs_cfg_remove(&parsed, "com.test.g5"));

	/* Malformed config tolerance */
	assert(!rw_gs_cfg_parse("# empty\nbad\ngame=nodot|x|1|1|1|75|1|1|0\ngame=a.b|x|1|2\n", &parsed));
	assert(rw_gs_cfg_parse("enabled=0\nauto_restore=1\ngame=com.a.b|ok|1|2|-1|80|4|1|6\ngame=bad|skip|1|1|1|75|1|1|0\n", &parsed));
	assert(parsed.enabled == 0 && parsed.auto_restore == 1 && parsed.count == 1u);
	assert(parsed.games[0].fan_policy == -1 && parsed.games[0].fs_margin_pt == 6);

	/* Active state round-trip */
	rw_gs_active_t act, act_out;
	memset(&act, 0, sizeof(act));
	act.active = 1;
	snprintf(act.bundle_id, sizeof(act.bundle_id), "com.tencent.smoba");
	act.perf_mode = RW_PERF_RISE;
	act.fan_policy = RW_FAN_POLICY_MANUAL;
	act.fan_duty = 85;
	act.rgb_mode = 4;
	act.fs_mode = RW_GS_FS_LANDSCAPE_KEEP_BOTTOM;
	act.fs_margin_pt = 4;
	assert(rw_gs_active_format(&act, buf, sizeof(buf)) > 0);
	assert(rw_gs_active_parse(buf, &act_out));
	assert(memcmp(&act, &act_out, sizeof(act)) == 0);
	assert(rw_gs_active_parse("active=1\nbundle_id=invalid\n", &act_out));
	assert(act_out.active == 0);
}

static void
test_non_destructive_resolver(void)
{
	rw_control_cfg_t daily, daily_snapshot, eff;
	rw_gs_game_t g;

	rw_control_cfg_defaults(&daily);
	daily.perf_mode = RW_PERF_BALANCED;
	daily.fan_policy = RW_FAN_POLICY_OFF;
	daily.fan_manual_duty = 55;
	daily.rgb_mode = 0;
	daily.rgb_bright = 100;
	daily.rgb_zones = 0;
	daily_snapshot = daily;

	memset(&g, 0, sizeof(g));
	snprintf(g.bundle_id, sizeof(g.bundle_id), "com.tencent.smoba");
	g.enabled = 1;
	g.perf_mode = RW_PERF_RISE;
	g.fan_policy = RW_FAN_POLICY_MANUAL;
	g.fan_duty = 90;
	g.rgb_mode = 4;

	rw_gs_resolve_effective_cfg(&daily, &g, &eff);
	assert(memcmp(&daily, &daily_snapshot, sizeof(daily)) == 0);
	assert(eff.perf_mode == RW_PERF_RISE);
	assert(eff.fan_policy == RW_FAN_POLICY_MANUAL && eff.fan_manual_duty == 90);
	assert(eff.rgb_mode == 4 && eff.rgb_bright == 200 && eff.rgb_zones == RW_RGB_ZONE_ALL);

	/* Follow daily (-1) preserves daily fields */
	g.perf_mode = -1;
	g.fan_policy = -1;
	g.rgb_mode = -1;
	rw_gs_resolve_effective_cfg(&daily, &g, &eff);
	assert(eff.perf_mode == RW_PERF_BALANCED);
	assert(eff.fan_policy == RW_FAN_POLICY_OFF && eff.fan_manual_duty == 55);
	assert(eff.rgb_mode == 0 && eff.rgb_bright == 100 && eff.rgb_zones == 0);
	assert(memcmp(&daily, &daily_snapshot, sizeof(daily)) == 0);
}

static void
test_transition_matrix(void)
{
	rw_gs_cfg_t cfg;
	rw_gs_game_t g2;
	int idx = -1;

	rw_gs_cfg_defaults(&cfg);
	memset(&g2, 0, sizeof(g2));
	snprintf(g2.bundle_id, sizeof(g2.bundle_id), "com.mihoyo.ys");
	snprintf(g2.display_name, sizeof(g2.display_name), "Genshin");
	g2.enabled = 1;
	assert(rw_gs_cfg_upsert(&cfg, &g2));

	/* Enter */
	assert(rw_gs_eval_transition(&cfg, false, false, false, "com.tencent.smoba", "", 1, 0, &idx) == RW_GS_ACT_ENTER && idx == 0);
	/* Steady */
	assert(rw_gs_eval_transition(&cfg, false, false, false, "com.tencent.smoba", "com.tencent.smoba", 1, 1, &idx) == RW_GS_ACT_NONE && idx == 0);
	/* Config gen bumped while active -> switch/reapply */
	assert(rw_gs_eval_transition(&cfg, false, false, false, "com.tencent.smoba", "com.tencent.smoba", 2, 1, &idx) == RW_GS_ACT_SWITCH && idx == 0);
	/* Game A -> Game B */
	assert(rw_gs_eval_transition(&cfg, false, false, false, "com.mihoyo.ys", "com.tencent.smoba", 2, 2, &idx) == RW_GS_ACT_SWITCH && idx == 1);
	/* Non-game / Home / blank / lock -> exit */
	assert(rw_gs_eval_transition(&cfg, false, false, false, "com.tencent.xin", "com.tencent.smoba", 2, 2, &idx) == RW_GS_ACT_EXIT);
	assert(rw_gs_eval_transition(&cfg, false, false, false, "", "com.tencent.smoba", 2, 2, &idx) == RW_GS_ACT_EXIT);
	assert(rw_gs_eval_transition(&cfg, false, true, false, "com.tencent.smoba", "com.tencent.smoba", 2, 2, &idx) == RW_GS_ACT_EXIT);
	assert(rw_gs_eval_transition(&cfg, false, false, true, "com.tencent.smoba", "com.tencent.smoba", 2, 2, &idx) == RW_GS_ACT_EXIT);
	/* Disabled sentinel or master off always exits active */
	assert(rw_gs_eval_transition(&cfg, true, false, false, "com.tencent.smoba", "com.tencent.smoba", 2, 2, &idx) == RW_GS_ACT_EXIT);
	assert(rw_gs_eval_transition(&cfg, true, false, false, "com.tencent.smoba", "", 2, 2, &idx) == RW_GS_ACT_NONE);
	cfg.enabled = 0;
	assert(rw_gs_eval_transition(&cfg, false, false, false, "com.tencent.smoba", "com.tencent.smoba", 2, 2, &idx) == RW_GS_ACT_EXIT);
	/* auto_restore=0 keeps active on exit/lock/blank */
	cfg.enabled = 1;
	cfg.auto_restore = 0;
	assert(rw_gs_eval_transition(&cfg, false, false, false, "com.tencent.xin", "com.tencent.smoba", 2, 2, &idx) == RW_GS_ACT_NONE);
	assert(rw_gs_eval_transition(&cfg, false, true, false, "com.tencent.smoba", "com.tencent.smoba", 2, 2, &idx) == RW_GS_ACT_NONE);
	assert(rw_gs_eval_transition(&cfg, false, false, true, "com.tencent.smoba", "com.tencent.smoba", 2, 2, &idx) == RW_GS_ACT_NONE);
	/* Disabled individual game */
	cfg.auto_restore = 1;
	cfg.games[0].enabled = 0;
	assert(rw_gs_eval_transition(&cfg, false, false, false, "com.tencent.smoba", "com.tencent.smoba", 2, 2, &idx) == RW_GS_ACT_EXIT);
}

static void
test_landscape_insets(void)
{
	double t = 0, l = 0, b = 0, r = 0;

	/* Off: untouched */
	rw_gs_transform_landscape_insets(0.0, 59.0, 21.0, 59.0, RW_GS_FS_OFF, 0, &t, &l, &b, &r);
	assert(t == 0.0 && l == 59.0 && b == 21.0 && r == 59.0);

	/* Keep bottom: zeros left/right, preserves bottom=21 */
	rw_gs_transform_landscape_insets(0.0, 59.0, 21.0, 59.0, RW_GS_FS_LANDSCAPE_KEEP_BOTTOM, 0, &t, &l, &b, &r);
	assert(t == 0.0 && l == 0.0 && b == 21.0 && r == 0.0);

	/* Keep bottom with margin=12 caps 59->12 and preserves smaller value 8->8 */
	rw_gs_transform_landscape_insets(0.0, 59.0, 21.0, 8.0, RW_GS_FS_LANDSCAPE_KEEP_BOTTOM, 12, &t, &l, &b, &r);
	assert(t == 0.0 && l == 12.0 && b == 21.0 && r == 8.0);

	/* Full all caps all 4 edges */
	rw_gs_transform_landscape_insets(10.0, 59.0, 21.0, 59.0, RW_GS_FS_FULL_ALL, 0, &t, &l, &b, &r);
	assert(t == 0.0 && l == 0.0 && b == 0.0 && r == 0.0);

	/* NaN / Inf / negative safety */
	rw_gs_transform_landscape_insets(NAN, INFINITY, -5.0, 62.0, RW_GS_FS_FULL_ALL, 99, &t, &l, &b, &r);
	assert(t == 0.0 && l == 0.0 && b == 0.0 && r == 24.0);
}

int
main(void)
{
	assert(rw_gs_frequency_fraction(1017600, 1017600, 4320000) == 0);
	assert(rw_gs_frequency_fraction(1958400, 1017600, 4320000) < 0.30);
	assert(rw_gs_frequency_fraction(4320000, 1017600, 4320000) == 1);
	assert(rw_gs_frequency_fraction(630, 160, 1100) == 0.5);
	assert(rw_gs_frequency_fraction(0, 160, 1100) == 0);
	assert(rw_gs_frequency_fraction(1200, 160, 1100) == 1);
	assert(rw_gs_frequency_fraction(660, 160, 0) == 0);
	test_defaults_and_validation();
	test_upsert_remove_and_roundtrip();
	test_non_destructive_resolver();
	test_transition_matrix();
	test_landscape_insets();
	{
		rw_gs_dock_telem_t dt;
		rw_gs_dock_init(&dt);
		assert(dt.trig_lx == 260u && dt.trig_ly == 520u && dt.trig_rx == 260u && dt.trig_ry == 2168u);
		assert(!rw_gs_parse_triggers_stats(NULL, &dt));
		assert(rw_gs_parse_triggers_stats(
		    "ready=1 en=1 dark=0 mode=1 sar0=0x20226205(ok=1,st=0,pr=7,diff=-3,err=0) "
		    "sar1=0x20226205(ok=1,st=1,pr=12,diff=9,err=0) map=9999,5000,120,2200 aot=4", &dt));
		assert(dt.trig_valid && dt.trig_ready == 1 && dt.trig_en == 1 && dt.trig_mode == 1);
		assert(dt.trig_sar0_ok == 1 && dt.trig_sar1_ok == 1);
		assert(dt.trig_l_pr == 7u && dt.trig_l_diff == -3);
		assert(dt.trig_r_pr == 12u && dt.trig_r_diff == 9);
		assert(dt.trig_lx == 1215u && dt.trig_ly == 2687u && dt.trig_rx == 120u && dt.trig_ry == 2200u);
		assert(dt.trig_aot == 4u);
		for (int p = 0; p < 3; p++) {
			uint32_t lx, ly, rx, ry, rlx, rly, rrx, rry;
			double u, v;
			rw_gs_trig_preset_coords(p, &lx, &ly, &rx, &ry);
			rw_gs_trig_px_to_land(lx, ly, &u, &v);
			rw_gs_trig_land_to_px(u, v, &rlx, &rly);
			assert(rlx == lx && rly == ly);
			rw_gs_trig_px_to_land(rx, ry, &u, &v);
			rw_gs_trig_land_to_px(u, v, &rrx, &rry);
			assert(rrx == rx && rry == ry);
		}
		uint32_t cx, cy;
		rw_gs_trig_land_to_px(-0.5, 2.0, &cx, &cy);
		assert(cx == 0u && cy == 0u);
		rw_gs_trig_land_to_px(1.5, -1.0, &cx, &cy);
		assert(cx == 1215u && cy == 2687u);

		/* Per-game trigger config: 9-field backward-compat & 14-field round-trip */
		rw_gs_game_t gp9, gp14;
		assert(rw_gs_parse_game_line("com.test.fps|FPS|1|2|2|80|0|1|0", &gp9));
		assert(gp9.trig_mode == -1 && gp9.trig_lx == 260u && gp9.trig_ry == 2168u);
		assert(rw_gs_parse_game_line("com.test.fps|FPS|1|2|2|80|0|1|0|1|950|480|9999|5000", &gp14));
		assert(gp14.trig_mode == 1 && gp14.trig_lx == 950u && gp14.trig_ly == 480u);
		assert(gp14.trig_rx == 1215u && gp14.trig_ry == 2687u);
		rw_gs_cfg_t tcfg, tcfg2;
		rw_gs_cfg_empty(&tcfg);
		assert(rw_gs_cfg_upsert(&tcfg, &gp14));
		char fmtbuf[1024];
		assert(rw_gs_cfg_format(&tcfg, fmtbuf, sizeof(fmtbuf)) > 0);
		assert(strstr(fmtbuf, "|1|950|480|1215|2687") != NULL);
		assert(rw_gs_cfg_parse(fmtbuf, &tcfg2));
		assert(tcfg2.count == 1u && tcfg2.games[0].trig_mode == 1 && tcfg2.games[0].trig_lx == 950u);

		/* Wave 13.5 adversarial: reject 15-field malformed line */
		assert(!rw_gs_parse_game_line("com.bad.f|Bad|1|2|1|75|3|1|0|1|260|520|260|2168|999", &gp14));

		/* Wave 13.5 adversarial: bottom-edge px=0 coordinate round-trips cleanly */
		assert(rw_gs_parse_game_line("com.edge.z|Edge|1|2|1|75|3|1|0|1|0|520|260|2168", &gp14));
		assert(gp14.trig_mode == 1 && gp14.trig_lx == 0u && gp14.trig_ly == 520u && gp14.trig_rx == 260u && gp14.trig_ry == 2168u);

		/* Wave 13.5 adversarial: 32 full 14-field games fit in 8192 but fail cleanly in 4096 */
		rw_gs_cfg_t full32;
		rw_gs_cfg_empty(&full32);
		for (int i = 0; i < (int)RW_GS_MAX_GAMES; i++) {
			rw_gs_game_t fg;
			memset(&fg, 0, sizeof(fg));
			snprintf(fg.bundle_id, sizeof(fg.bundle_id), "com.stress.longbundleidname%02d.game%02d", i, i);
			snprintf(fg.display_name, sizeof(fg.display_name), "LongGameName_%02d_TestTitle_%02d_XYZ_ABC_1234567890", i, i);
			fg.enabled = 1;
			fg.perf_mode = RW_PERF_DIABLO;
			fg.fan_policy = RW_FAN_POLICY_MANUAL;
			fg.fan_duty = 100;
			fg.rgb_mode = 5;
			fg.fs_mode = RW_GS_FS_LANDSCAPE_KEEP_BOTTOM;
			fg.fs_margin_pt = 12;
			fg.trig_mode = 1;
			fg.trig_lx = 1000u; fg.trig_ly = 2000u; fg.trig_rx = 1100u; fg.trig_ry = 2500u;
			assert(rw_gs_cfg_upsert(&full32, &fg));
		}
		char b4k[4096];
		char b8k[8192];
		assert(rw_gs_cfg_format(&full32, b4k, sizeof(b4k)) == -1);
		assert(rw_gs_cfg_format(&full32, b8k, sizeof(b8k)) > 0);
	}
	printf("ALL_GAMESPACE_HOST_TESTS_PASSED\n");
	return 0;
}
"""


def find_compilers() -> list[tuple[str, str]]:
    out: list[tuple[str, str]] = []
    for label, cands in (
        ("clang", ("/usr/bin/clang-18", "/usr/bin/clang", "clang-18", "clang")),
        ("gcc", ("/usr/bin/gcc", "/usr/bin/gcc-13", "gcc", "gcc-13")),
    ):
        for cand in cands:
            found = shutil.which(cand)
            if found:
                out.append((label, found))
                break
    if not out:
        raise RuntimeError("No host C compiler found")
    return out


def compiler_supports_asan(cc: str, tmp: Path) -> bool:
    p = tmp / "probe.c"
    b = tmp / "probe"
    p.write_text("int main(void){return 0;}\n", encoding="utf-8")
    r = subprocess.run([cc, "-fsanitize=address,undefined", str(p), "-o", str(b)], capture_output=True)
    return r.returncode == 0


def main() -> int:
    print("=== Host Suite: RedMagic Game Space v1 ===")
    test_static_invariants()
    gctl_src = (RMCTL / "rw_gamectl.c").read_text(encoding="utf-8")
    assert "RW_GS_SAVED_TRIG_MAP_PATH" in gctl_src, "missing global trigger map save/restore"
    assert "RW_PANEL_ACL_DISABLE_SENTINEL" in gctl_src, "missing ACL persistence sentinel"
    compilers = find_compilers()
    with tempfile.TemporaryDirectory(prefix="gamespace_host_") as td:
        tmp = Path(td)
        hp = tmp / "harness.c"
        hp.write_text(HARNESS_C, encoding="utf-8")
        env = dict(os.environ)
        env["ASAN_OPTIONS"] = (
            "detect_leaks=0:halt_on_error=1:abort_on_error=1"
            if sys.platform == "darwin"
            else "detect_leaks=1:halt_on_error=1:abort_on_error=1"
        )
        env["UBSAN_OPTIONS"] = "print_stacktrace=1:halt_on_error=1"
        san_ok = 0
        for label, cc in compilers:
            use_san = compiler_supports_asan(cc, tmp)
            opt = "-O1" if use_san else "-O2"
            san = ["-fsanitize=address,undefined", "-fno-sanitize-recover=undefined", "-fno-omit-frame-pointer"] if use_san else []
            bp = tmp / f"test_gs_{label}"
            subprocess.run(
                [cc, "-std=c11", opt, "-g", "-Wall", "-Wextra", "-Werror", *san, f"-I{RMCTL}", str(hp), "-o", str(bp)],
                check=True,
            )
            res = subprocess.run([str(bp)], env=env, capture_output=True, text=True, check=False)
            if res.returncode != 0 or "ALL_GAMESPACE_HOST_TESTS_PASSED" not in res.stdout:
                raise SystemExit(f"FAILED ({label}): rc={res.returncode}\n{res.stdout}\n{res.stderr}")
            if use_san:
                san_ok += 1
                print(f"  [2/3] ASan+LSan+UBSan -Wall -Wextra -Werror ({label}: {cc}) PASS")
            else:
                print(f"  [3/3] Strict -O2 -Wall -Wextra -Werror ({label}: {cc}) PASS")
        assert san_ok >= 1
    print("ALL_GAMESPACE_HOST_TESTS_OK")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
