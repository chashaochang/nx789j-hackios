#!/usr/bin/env python3
"""
Dual-compiler (clang + gcc) strict ASan+LSan+UBSan (-Wall -Wextra -Werror)
host verification suite for NX789J Android-style global edge-back gesture.
"""
from __future__ import annotations

import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

WT = Path(__file__).resolve().parents[2]
EB_DIR = WT / "userland/edgeback"
BSD_DIR = WT / "patches/xnu-12377/added/bsd"
BSD_SYS = BSD_DIR / "sys"
BSD_DEV = BSD_DIR / "dev"

STATIC_FILES = [
    BSD_SYS / "redwood_edgeback.h",
    BSD_DEV / "redwood_edgeback_core.h",
    BSD_DEV / "redwood_edgeback.c",
    BSD_SYS / "redwood_input.h",
    BSD_DEV / "redwood_input.c",
    EB_DIR / "rw_edgeback_ui_math.h",
    EB_DIR / "RedwoodEdgeBack.m",
    EB_DIR / "RedwoodEdgeBackApp.m",
    EB_DIR / "RedwoodEdgeBackPrefsUI.h",
    EB_DIR / "RedwoodEdgeBackPrefsUI.m",
    EB_DIR / "rw_edgebackctl.c",
    Path(__file__).resolve(),
]


def strip_c_comments(src: str) -> str:
    s = re.sub(r"/\*.*?\*/", "", src, flags=re.S)
    return re.sub(r"//.*", "", s)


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
        raise RuntimeError("No host C compiler (clang/gcc) found in PATH")
    return out


def compiler_supports_asan_ubsan(cc: str, tmp: Path) -> bool:
    probe_c = tmp / "asan_probe.c"
    probe_bin = tmp / "asan_probe"
    probe_c.write_text("int main(void) { return 0; }\n", encoding="utf-8")
    res = subprocess.run(
        [cc, "-fsanitize=address,undefined", "-fno-sanitize-recover=undefined", str(probe_c), "-o", str(probe_bin)],
        capture_output=True, text=True, check=False,
    )
    return res.returncode == 0


def test_static_invariants() -> None:
    for p in STATIC_FILES:
        assert p.is_file(), f"Missing file: {p}"
        assert b"\r" not in p.read_bytes(), f"CR byte in {p}"

    for kp in (BSD_SYS / "redwood_edgeback.h", BSD_DEV / "redwood_edgeback_core.h", BSD_DEV / "redwood_edgeback.c"):
        nc = strip_c_comments(kp.read_text(encoding="utf-8"))
        assert not re.search(r"\b(float|double|__uint128_t|__int128)\b", nc), f"Forbidden FP/128-bit type in {kp.name}"

    sb_src = (EB_DIR / "RedwoodEdgeBack.m").read_text(encoding="utf-8")
    sb_nc = strip_c_comments(sb_src)
    app_nc = strip_c_comments((EB_DIR / "RedwoodEdgeBackApp.m").read_text(encoding="utf-8"))
    prefs_ui_h_nc = strip_c_comments((EB_DIR / "RedwoodEdgeBackPrefsUI.h").read_text(encoding="utf-8"))
    prefs_ui_nc = strip_c_comments((EB_DIR / "RedwoodEdgeBackPrefsUI.m").read_text(encoding="utf-8"))
    ctl_nc = strip_c_comments((EB_DIR / "rw_edgebackctl.c").read_text(encoding="utf-8"))
    for fname, txt in (
        ("RedwoodEdgeBack.m", sb_nc),
        ("RedwoodEdgeBackApp.m", app_nc),
        ("RedwoodEdgeBackPrefsUI.h", prefs_ui_h_nc),
        ("RedwoodEdgeBackPrefsUI.m", prefs_ui_nc),
        ("rw_edgebackctl.c", ctl_nc),
    ):
        assert "PrivateFrameworks" not in txt, f"PrivateFrameworks found in {fname}"
    assert "rw_eb_wkwebview_should_skip_geometry_update" in app_nc, (
        "Expected rw_eb_wkwebview_should_skip_geometry_update guard in RedwoodEdgeBackApp.m"
    )
    assert "_frameOrBoundsMayHaveChanged" in app_nc, (
        "Expected _frameOrBoundsMayHaveChanged hook in RedwoodEdgeBackApp.m"
    )
    for fname, txt in (
        ("RedwoodEdgeBack.m", sb_nc),
        ("RedwoodEdgeBackApp.m", app_nc),
        ("RedwoodEdgeBackPrefsUI.h", prefs_ui_h_nc),
        ("RedwoodEdgeBackPrefsUI.m", prefs_ui_nc),
    ):
        assert "NSTimer" not in txt, f"NSTimer forbidden in {fname}"
        assert "dispatch_source_set_timer" not in txt, f"dispatch_source_set_timer forbidden in {fname}"
    for pref_key in (
        "enabled", "backToHomeAtRoot", "edgeMode", "visualStyle",
        "sensitivity", "dragDistance", "hapticStrength", "landscapeMode",
        "disableOnHome", "avoidKeyboard", "bottomExclusion",
    ):
        assert f'@"{pref_key}"' in prefs_ui_nc, f"Missing preference key {pref_key} in RedwoodEdgeBackPrefsUI.m"
    assert "shadowPath" in sb_nc, "Expected bgLayer.shadowPath optimization in RedwoodEdgeBack.m"
    assert 'objc_getClass("UIGlassEffect")' in sb_nc, "UIGlassEffect must be loaded at runtime via objc_getClass"
    assert "UIGlassEffect" not in sb_nc.replace('objc_getClass("UIGlassEffect")', ""), \
        "UIGlassEffect must only be referenced via runtime objc_getClass lookup"
    assert "rw_eb_glass_notch_calc" in sb_nc, "Expected rw_eb_glass_notch_calc in RedwoodEdgeBack.m"
    assert "UIBlurEffectStyleSystemUltraThinMaterial" in sb_nc, "Expected SystemUltraThinMaterial in RedwoodEdgeBack.m"
    assert "glassView.maskView" in sb_nc, "Expected glassView.maskView backdrop-safe masking in RedwoodEdgeBack.m"
    assert "glassView.layer.mask" not in sb_nc, "glassView.layer.mask breaks CABackdropLayer capture"
    assert "CAGradientLayer" in sb_nc and "eb_create_notch_cgpath" in sb_nc
    for title in (
        "流光弧形 · 液态玻璃 (推荐)",
        "流光弧形 · 经典暗色",
        "悬浮胶囊 · 经典安卓",
        "液态玻璃",
        "经典暗色",
        "悬浮胶囊",
        "较窄 (22 pt)",
        "标准 (34 pt · 推荐)",
        "极宽 (40 pt · 戴壳易触发)",
        "较窄 22pt",
        "标准 34pt",
        "极宽 40pt",
        "轻快 (22 pt)",
        "标准 (28 pt · 推荐)",
        "防误触 (38 pt)",
        "轻快 22pt",
        "标准 28pt",
        "较长 38pt",
    ):
        assert f'@"{title}"' in prefs_ui_nc, f"Missing updated option title {title} in RedwoodEdgeBackPrefsUI.m"
    for forbidden_entry2 in (
        "viewDidAppear:",
        "RWEdgeBackNavBarLauncher",
        "rw_eb_title_is_settings_root",
        "rw_eb_maybe_attach_root_nav_button",
        "hook_prefsViewDidAppear",
        "orig_prefsViewDidAppear",
        "openSettingsFromBarButton",
        "rw_eb_prefs_key_window",
        "item.rightBarButtonItem",
    ):
        assert forbidden_entry2 not in prefs_ui_nc, (
            f"Removed Entry 2 symbol {forbidden_entry2} must not be present in RedwoodEdgeBackPrefsUI.m"
        )
    install_body = prefs_ui_nc.split("rw_edgeback_install_preferences_ui", 1)[1]
    assert "rightBarButtonItem" not in install_body and "UIViewController" not in install_body, (
        "rw_edgeback_install_preferences_ui must not hook UIViewController / rightBarButtonItem"
    )
    for cfg_snippet in (
        "{ 22u, 34u, 40u }",
        "{ 22u, 28u, 38u }",
        "{ 8u, 10u, 14u }",
        "(self.prefSensitivity == 0) ? 10u : 8u",
        "cfg.top_exclude_permille = 100u;",
        "cfg.pending_timeout_ms = 165u;",
        "com.redwood.edgeback/gesture_state",
        "com.redwood.edgeback/test_arm",
        "rw_eb_pack_gesture_state",
    ):
        assert cfg_snippet in sb_nc, f"Missing updated tuning '{cfg_snippet}' in RedwoodEdgeBack.m"
    assert '"com.redwood.edgeback/test_arm"' in ctl_nc, "Missing com.redwood.edgeback/test_arm in rw_edgebackctl.c"
    assert '"com.redwood.edgeback/test_commit"' in ctl_nc, "Missing com.redwood.edgeback/test_commit in rw_edgebackctl.c"
    for app_snippet in (
        "gestureRecognizerShouldBegin:",
        "_sendTouchesForEvent:",
        "UIScrollViewDelayedTouchesBeganGestureRecognizer",
        "sendTouchesShouldBeginForDelayedTouches:",
        "rw_eb_snapshot_is_at_root",
        "rw_eb_should_claim_synth_touch",
        "rw_eb_should_claim_synth_touch_by_commit",
        "rw_eb_should_drop_responder_touches",
        "rw_eb_should_suppress_gr_state",
        "modal_depth",
        "com.redwood.edgeback/gesture_state",
        ".edgeback_scroll_guard_disabled",
    ):
        assert app_snippet in app_nc, f"Missing scroll-guard / modal invariant '{app_snippet}' in RedwoodEdgeBackApp.m"
    math_nc = strip_c_comments((EB_DIR / "rw_edgeback_ui_math.h").read_text(encoding="utf-8"))
    for math_snippet in (
        "modal_depth",
        "rw_eb_pack_gesture_state",
        "rw_eb_should_claim_synth_touch",
        "rw_eb_should_claim_synth_touch_by_commit",
        "rw_eb_should_drop_responder_touches",
        "rw_eb_should_drop_window_event",
        "rw_eb_snapshot_is_at_root",
        "rw_eb_should_suppress_gr_state",
    ):
        assert math_snippet in math_nc, f"Missing helper/field '{math_snippet}' in rw_edgeback_ui_math.h"
    core_nc = strip_c_comments((BSD_DEV / "redwood_edgeback_core.h").read_text(encoding="utf-8"))
    assert "offsetof(struct rw_eb_actions, flush_buf)" in core_nc, "Expected rw_eb_actions_reset offsetof optimization"
    print("  [1/2] Static LF=0, FP_ARITH=0, 0 PrivateFrameworks, 0 idle timers PASS")


TEST_C = r"""
#include <assert.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "sys/redwood_edgeback.h"
#include "dev/redwood_edgeback_core.h"
#include "rw_edgeback_ui_math.h"

/* libredwood26_edgefix.ldid @ 0x17490 edge=1 thresholds on 0..65535 */
static bool
libredwood_marks_edge(uint32_t norm_x, uint32_t norm_y)
{
	return (norm_x < 1293u || norm_x > 64242u || norm_y < 731u || norm_y > 64365u);
}

static void
step_attached_machine(struct rw_eb_machine *m)
{
	struct rw_eb_actions act;
	rw_eb_machine_init(m, false);
	rw_eb_set_ui_attached(m, true, 0ULL, &act);
}

static void
test_abi_and_sanitize(void)
{
	struct rw_edgeback_config c = rw_eb_config_default();
	assert(sizeof(struct rw_edgeback_config) == 72u);
	assert(sizeof(struct rw_edgeback_context) == 16u);
	assert(sizeof(struct rw_edgeback_ui_event) == 32u);
	assert(sizeof(struct rw_edgeback_stats) == 112u);
	assert(sizeof(struct rw_edgeback_synth_req) == 8u);
	assert(offsetof(struct rw_eb_actions, flush_buf) < sizeof(struct rw_eb_actions) / 3u);
	assert(c.enabled == 1u && c.edge_mask == RW_EB_EDGE_RIGHT);
	assert(c.edge_width_pt == 22u && c.slop_pt == 10u && c.arm_dist_pt == 34u);

	c.edge_width_pt = 999u;
	c.slop_pt = 1u;
	c.arm_dist_pt = 9u;
	c.cancel_hyst_pt = 99u;
	c.landscape_mode = 99u;
	c.haptic_strength = 99u;
	rw_eb_config_sanitize(&c);
	assert(c.edge_width_pt == 40u);
	assert(c.slop_pt == 5u);
	assert(c.arm_dist_pt == 18u);
	assert(c.cancel_hyst_pt <= c.arm_dist_pt - 6u);
	assert(c.landscape_mode == RW_EB_LANDSCAPE_DOUBLE_SWIPE);
	assert(c.haptic_strength == RW_EB_HAPTIC_MEDIUM);
}

static void
test_orientations_and_edgefix_parity(void)
{
	static const uint32_t orients[4] = {
		RW_EB_ORIENT_PORTRAIT,
		RW_EB_ORIENT_UPSIDE_DOWN,
		RW_EB_ORIENT_LANDSCAPE_RIGHT,
		RW_EB_ORIENT_LANDSCAPE_LEFT,
	};
	for (size_t i = 0; i < 4; i++) {
		uint32_t ori = orients[i];
		uint32_t ui_w = rw_eb_orient_is_landscape(ori) ? RW_EB_PHYS_H : RW_EB_PHYS_W;
		uint32_t ui_h = rw_eb_orient_is_landscape(ori) ? RW_EB_PHYS_W : RW_EB_PHYS_H;
		uint32_t tx = ui_w / 3u;
		uint32_t ty = ui_h / 2u;
		uint32_t nx = 0u, ny = 0u;
		int32_t rux = 0, ruy = 0;
		uint32_t rw = 0u, rh = 0u;

		rw_eb_ui_to_norm(ori, tx, ty, &nx, &ny);
		rw_eb_norm_to_ui(ori, nx, ny, &rux, &ruy, &rw, &rh);
		assert(rw == ui_w && rh == ui_h);
		assert(abs((int)tx - rux) <= 1 && abs((int)ty - ruy) <= 1);

		/* Verify synthetic start at logical x=3px hits libredwood26_edgefix edge=1 */
		rw_eb_ui_to_norm(ori, 3u, ui_h * 38u / 100u, &nx, &ny);
		assert(libredwood_marks_edge(nx, ny));
		/* Verify synthetic end at 54% screen width is safely away from all edges */
		rw_eb_ui_to_norm(ori, ui_w * 54u / 100u, ui_h * 38u / 100u, &nx, &ny);
		assert(!libredwood_marks_edge(nx, ny));
	}
}

static void
test_fail_open_and_context_gating(void)
{
	struct rw_eb_machine m;
	struct rw_eb_actions act;
	uint32_t nx = 0u, ny = 0u;

	/* Headless / UI not attached -> fail open */
	rw_eb_machine_init(&m, false);
	rw_eb_ui_to_norm(RW_EB_ORIENT_PORTRAIT, 1210u, 1200u, &nx, &ny);
	rw_eb_step_touch(&m, REDWOOD_TOUCH_DOWN, 0u, nx, ny, 100ULL, 10000ULL, true, &act);
	assert(!act.consumed && m.state == RW_EB_STATE_PASSTHROUGH);
	rw_eb_step_touch(&m, REDWOOD_TOUCH_UP, 0u, nx, ny, 200ULL, 20000ULL, true, &act);
	assert(!act.consumed && m.state == RW_EB_STATE_IDLE);

	/* Attached, test locked / screen off / overlay / home / excluded / keyboard */
	step_attached_machine(&m);
	uint32_t gate_flags[] = {
		RW_EB_CTX_SCREEN_OFF,
		RW_EB_CTX_LOCKED,
		RW_EB_CTX_OVERLAY_OPEN,
		RW_EB_CTX_APP_EXCLUDED,
		RW_EB_CTX_HOME_SCREEN,
	};
	for (size_t i = 0; i < sizeof(gate_flags) / sizeof(gate_flags[0]); i++) {
		struct rw_edgeback_context ctx = { RW_EB_ABI_VERSION, RW_EB_ORIENT_PORTRAIT, gate_flags[i], 0u };
		rw_eb_set_context(&m, &ctx, 300ULL, 30000ULL, &act);
		rw_eb_step_touch(&m, REDWOOD_TOUCH_DOWN, 0u, nx, ny, 400ULL, 40000ULL, true, &act);
		assert(!act.consumed);
		rw_eb_step_touch(&m, REDWOOD_TOUCH_UP, 0u, nx, ny, 500ULL, 50000ULL, true, &act);
		assert(m.state == RW_EB_STATE_IDLE);
	}

	/* On home screen with disable_on_home=0 -> allowed! */
	m.cfg.disable_on_home = 0u;
	rw_eb_step_touch(&m, REDWOOD_TOUCH_DOWN, 0u, nx, ny, 600ULL, 60000ULL, true, &act);
	assert(act.consumed && m.state == RW_EB_STATE_PENDING);
	rw_eb_step_touch(&m, REDWOOD_TOUCH_UP, 0u, nx, ny, 700ULL, 70000ULL, true, &act);
	assert(m.state == RW_EB_STATE_IDLE);

	/* Keyboard avoidance: y = 75% (2016px) bypassed when KEYBOARD_UP */
	{
		struct rw_edgeback_context ctx = { RW_EB_ABI_VERSION, RW_EB_ORIENT_PORTRAIT, RW_EB_CTX_KEYBOARD_UP, 0u };
		rw_eb_set_context(&m, &ctx, 800ULL, 80000ULL, &act);
		rw_eb_ui_to_norm(RW_EB_ORIENT_PORTRAIT, 1210u, 2016u, &nx, &ny);
		rw_eb_step_touch(&m, REDWOOD_TOUCH_DOWN, 0u, nx, ny, 900ULL, 90000ULL, true, &act);
		assert(!act.consumed);
		rw_eb_step_touch(&m, REDWOOD_TOUCH_UP, 0u, nx, ny, 1000ULL, 100000ULL, true, &act);
	}
}

static void
test_right_and_left_commit_and_synth_playback(void)
{
	struct rw_eb_machine m;
	struct rw_eb_actions act;
	uint32_t nx = 0u, ny = 0u;

	step_attached_machine(&m);

	/* Right edge pull inward (leftward) */
	rw_eb_ui_to_norm(RW_EB_ORIENT_PORTRAIT, 1210u, 1500u, &nx, &ny);
	rw_eb_step_touch(&m, REDWOOD_TOUCH_DOWN, 0u, nx, ny, 1000ULL, 100000ULL, true, &act);
	assert(act.consumed && act.arm_pending_timer && m.state == RW_EB_STATE_PENDING);

	/* Cross slop (36px inward, dy=6px -> valid horizontal angle) */
	rw_eb_ui_to_norm(RW_EB_ORIENT_PORTRAIT, 1174u, 1506u, &nx, &ny);
	rw_eb_step_touch(&m, REDWOOD_TOUCH_MOVE, 0u, nx, ny, 2000ULL, 110000ULL, true, &act);
	assert(act.consumed && act.cancel_pending_timer && m.state == RW_EB_STATE_DRAGGING);
	assert(act.ui_evt_count == 1u && act.ui_evts[0].kind == RW_EB_EVT_START);
	assert(act.ui_evts[0].side == RW_EB_EDGE_RIGHT);
	assert(act.haptic_peak == 0u);

	/* Cross arm_dist (108px inward) -> ARMED + haptic */
	rw_eb_ui_to_norm(RW_EB_ORIENT_PORTRAIT, 1102u, 1510u, &nx, &ny);
	rw_eb_step_touch(&m, REDWOOD_TOUCH_MOVE, 0u, nx, ny, 3000ULL, 130000ULL, true, &act);
	assert(act.consumed && m.state == RW_EB_STATE_ARMED);
	assert(act.ui_evt_count == 1u && act.ui_evts[0].kind == RW_EB_EVT_ARMED);
	assert(act.haptic_peak == 21000u);

	/* Lift -> COMMIT + start synthetic left-edge swipe on finger 9 */
	rw_eb_step_touch(&m, REDWOOD_TOUCH_UP, 0u, nx, ny, 4000ULL, 150000ULL, true, &act);
	assert(act.consumed && m.state == RW_EB_STATE_IDLE);
	assert(act.ui_evt_count == 1u && act.ui_evts[0].kind == RW_EB_EVT_COMMIT);
	assert(act.has_synth_sample && act.synth_sample.type == REDWOOD_TOUCH_DOWN);
	assert(act.synth_sample.finger == RW_EB_SYNTH_FINGER);
	assert(libredwood_marks_edge(act.synth_sample.x, act.synth_sample.y));
	assert(act.arm_synth_timer && m.synth_active);

	/* Play out all 10 MOVE steps + final UP */
	uint32_t prev_x = 0u;
	uint32_t sgen = act.synth_timer_gen;
	for (uint32_t step = 1u; step <= RW_EB_SYNTH_STEPS; step++) {
		int32_t sx = 0, sy = 0;
		rw_eb_step_synth_tick(&m, sgen, 5000ULL + step * 100ULL, &act);
		assert(act.has_synth_sample && act.synth_sample.type == REDWOOD_TOUCH_MOVE);
		assert(act.synth_sample.finger == RW_EB_SYNTH_FINGER);
		assert(act.arm_synth_timer && m.synth_active);
		sgen = act.synth_timer_gen;
		rw_eb_norm_to_ui(RW_EB_ORIENT_PORTRAIT, act.synth_sample.x, act.synth_sample.y, &sx, &sy, NULL, NULL);
		assert((uint32_t)sx > prev_x);
		prev_x = (uint32_t)sx;
	}
	assert(prev_x >= 640u);
	rw_eb_step_synth_tick(&m, sgen, 7000ULL, &act);
	assert(act.has_synth_sample && act.synth_sample.type == REDWOOD_TOUCH_UP);
	assert(!m.synth_active);
}

static void
test_flushes_and_rejections(void)
{
	struct rw_eb_machine m;
	struct rw_eb_actions act;
	uint32_t nx = 0u, ny = 0u;

	/* 1. Tap flush (enable left+right to cover left-edge tap replay) */
	step_attached_machine(&m);
	m.cfg.edge_mask = RW_EB_EDGE_BOTH;
	rw_eb_ui_to_norm(RW_EB_ORIENT_PORTRAIT, 8u, 1200u, &nx, &ny);
	rw_eb_step_touch(&m, REDWOOD_TOUCH_DOWN, 0u, nx, ny, 111ULL, 10000ULL, true, &act);
	rw_eb_ui_to_norm(RW_EB_ORIENT_PORTRAIT, 10u, 1202u, &nx, &ny);
	rw_eb_step_touch(&m, REDWOOD_TOUCH_MOVE, 0u, nx, ny, 222ULL, 18000ULL, true, &act);
	rw_eb_step_touch(&m, REDWOOD_TOUCH_UP, 0u, nx, ny, 333ULL, 26000ULL, true, &act);
	assert(act.consumed && act.flush_count == 3u);
	assert(act.flush_buf[0].type == REDWOOD_TOUCH_DOWN && act.flush_buf[0].time_mach == 111ULL);
	assert(act.flush_buf[1].type == REDWOOD_TOUCH_MOVE && act.flush_buf[1].time_mach == 222ULL);
	assert(act.flush_buf[2].type == REDWOOD_TOUCH_UP && act.flush_buf[2].time_mach == 333ULL);
	assert(m.stats.flushed_tap == 1u && m.state == RW_EB_STATE_IDLE);

	/* 2. Vertical scroll flush */
	rw_eb_ui_to_norm(RW_EB_ORIENT_PORTRAIT, 1200u, 1200u, &nx, &ny);
	rw_eb_step_touch(&m, REDWOOD_TOUCH_DOWN, 0u, nx, ny, 400ULL, 40000ULL, true, &act);
	rw_eb_ui_to_norm(RW_EB_ORIENT_PORTRAIT, 1195u, 1236u, &nx, &ny);
	rw_eb_step_touch(&m, REDWOOD_TOUCH_MOVE, 0u, nx, ny, 410ULL, 48000ULL, true, &act);
	assert(!act.consumed && act.flush_count == 1u && m.stats.flushed_vertical == 1u);
	assert(m.state == RW_EB_STATE_PASSTHROUGH);
	rw_eb_step_touch(&m, REDWOOD_TOUCH_UP, 0u, nx, ny, 420ULL, 56000ULL, true, &act);
	assert(m.state == RW_EB_STATE_IDLE);

	/* 3. Diagonal angle fail (45 deg) */
	rw_eb_ui_to_norm(RW_EB_ORIENT_PORTRAIT, 1200u, 1200u, &nx, &ny);
	rw_eb_step_touch(&m, REDWOOD_TOUCH_DOWN, 0u, nx, ny, 500ULL, 60000ULL, true, &act);
	rw_eb_ui_to_norm(RW_EB_ORIENT_PORTRAIT, 1164u, 1236u, &nx, &ny);
	rw_eb_step_touch(&m, REDWOOD_TOUCH_MOVE, 0u, nx, ny, 510ULL, 68000ULL, true, &act);
	assert(!act.consumed && act.flush_count == 1u && m.stats.flushed_vertical == 2u);
	rw_eb_step_touch(&m, REDWOOD_TOUCH_UP, 0u, nx, ny, 520ULL, 76000ULL, true, &act);

	/* 4. Outward swipe flush */
	rw_eb_ui_to_norm(RW_EB_ORIENT_PORTRAIT, 1180u, 1200u, &nx, &ny);
	rw_eb_step_touch(&m, REDWOOD_TOUCH_DOWN, 0u, nx, ny, 600ULL, 80000ULL, true, &act);
	rw_eb_ui_to_norm(RW_EB_ORIENT_PORTRAIT, 1202u, 1200u, &nx, &ny);
	rw_eb_step_touch(&m, REDWOOD_TOUCH_MOVE, 0u, nx, ny, 610ULL, 88000ULL, true, &act);
	assert(!act.consumed && act.flush_count == 1u && m.stats.flushed_outward == 1u);
	rw_eb_step_touch(&m, REDWOOD_TOUCH_UP, 0u, nx, ny, 620ULL, 96000ULL, true, &act);

	/* 5. Pending timeout flush */
	rw_eb_ui_to_norm(RW_EB_ORIENT_PORTRAIT, 1210u, 1200u, &nx, &ny);
	rw_eb_step_touch(&m, REDWOOD_TOUCH_DOWN, 0u, nx, ny, 700ULL, 100000ULL, true, &act);
	assert(m.state == RW_EB_STATE_PENDING);
	rw_eb_step_pending_timeout(&m, act.pending_timer_gen, 200000ULL, &act);
	assert(act.flush_count == 1u && m.state == RW_EB_STATE_PASSTHROUGH && m.stats.flushed_timeout == 1u);
	rw_eb_step_touch(&m, REDWOOD_TOUCH_UP, 0u, nx, ny, 800ULL, 210000ULL, true, &act);
	assert(!act.consumed && m.state == RW_EB_STATE_IDLE);
}

static void
test_hysteresis_flick_and_cooldown(void)
{
	struct rw_eb_machine m;
	struct rw_eb_actions act;
	uint32_t nx = 0u, ny = 0u;

	step_attached_machine(&m);

	/* Hysteresis: arm at 105px, wobble back to 85px (> 102-36=66px) stays ARMED, back to 60px -> UNARMED */
	rw_eb_ui_to_norm(RW_EB_ORIENT_PORTRAIT, 1210u, 1200u, &nx, &ny);
	rw_eb_step_touch(&m, REDWOOD_TOUCH_DOWN, 0u, nx, ny, 10ULL, 100000ULL, true, &act);
	rw_eb_ui_to_norm(RW_EB_ORIENT_PORTRAIT, 1105u, 1200u, &nx, &ny);
	rw_eb_step_touch(&m, REDWOOD_TOUCH_MOVE, 0u, nx, ny, 20ULL, 120000ULL, true, &act);
	assert(m.state == RW_EB_STATE_ARMED && act.haptic_peak == 21000u);

	rw_eb_ui_to_norm(RW_EB_ORIENT_PORTRAIT, 1125u, 1200u, &nx, &ny);
	rw_eb_step_touch(&m, REDWOOD_TOUCH_MOVE, 0u, nx, ny, 30ULL, 130000ULL, true, &act);
	assert(m.state == RW_EB_STATE_ARMED && m.stats.gestures_unarmed == 0u);

	rw_eb_ui_to_norm(RW_EB_ORIENT_PORTRAIT, 1150u, 1200u, &nx, &ny);
	rw_eb_step_touch(&m, REDWOOD_TOUCH_MOVE, 0u, nx, ny, 40ULL, 140000ULL, true, &act);
	assert(m.state == RW_EB_STATE_DRAGGING && m.stats.gestures_unarmed == 1u);

	/* Re-arm within 120ms haptic cooldown -> haptic suppressed */
	rw_eb_ui_to_norm(RW_EB_ORIENT_PORTRAIT, 1100u, 1200u, &nx, &ny);
	rw_eb_step_touch(&m, REDWOOD_TOUCH_MOVE, 0u, nx, ny, 50ULL, 160000ULL, true, &act);
	assert(m.state == RW_EB_STATE_ARMED && act.haptic_peak == 0u);

	/* Outward cancel flick while still >= 66px: release velocity <= -900 px/s -> CANCEL */
	rw_eb_ui_to_norm(RW_EB_ORIENT_PORTRAIT, 1132u, 1200u, &nx, &ny);
	rw_eb_step_touch(&m, REDWOOD_TOUCH_MOVE, 0u, nx, ny, 60ULL, 175000ULL, true, &act);
	rw_eb_step_touch(&m, REDWOOD_TOUCH_UP, 0u, nx, ny, 65ULL, 177000ULL, true, &act);
	assert(m.stats.cancels == 1u && m.stats.commits == 0u && !m.synth_active);

	/* Fast inward flick commit (< arm_dist=102px, at 72px with vx >= 1650 px/s) after cooldown */
	rw_eb_ui_to_norm(RW_EB_ORIENT_PORTRAIT, 1210u, 1200u, &nx, &ny);
	rw_eb_step_touch(&m, REDWOOD_TOUCH_DOWN, 0u, nx, ny, 100ULL, 400000ULL, true, &act);
	rw_eb_ui_to_norm(RW_EB_ORIENT_PORTRAIT, 1170u, 1200u, &nx, &ny);
	rw_eb_step_touch(&m, REDWOOD_TOUCH_MOVE, 0u, nx, ny, 110ULL, 410000ULL, true, &act);
	rw_eb_ui_to_norm(RW_EB_ORIENT_PORTRAIT, 1138u, 1200u, &nx, &ny);
	rw_eb_step_touch(&m, REDWOOD_TOUCH_MOVE, 0u, nx, ny, 120ULL, 418000ULL, true, &act);
	assert(m.state == RW_EB_STATE_DRAGGING);
	rw_eb_step_touch(&m, REDWOOD_TOUCH_UP, 0u, nx, ny, 125ULL, 420000ULL, true, &act);
	assert(m.stats.commits == 1u && m.stats.commits_flick == 1u);
	assert(act.haptic_peak == 21000u && m.synth_active);
}

static void
test_multitouch_and_synth_collision(void)
{
	struct rw_eb_machine m;
	struct rw_eb_actions act;
	uint32_t nx = 0u, ny = 0u, nx2 = 0u, ny2 = 0u;

	step_attached_machine(&m);

	/* 1. Finger 0 in center, Finger 1 on edge -> bypassed */
	rw_eb_ui_to_norm(RW_EB_ORIENT_PORTRAIT, 600u, 1200u, &nx, &ny);
	rw_eb_step_touch(&m, REDWOOD_TOUCH_DOWN, 0u, nx, ny, 10ULL, 10000ULL, true, &act);
	rw_eb_ui_to_norm(RW_EB_ORIENT_PORTRAIT, 1210u, 1200u, &nx2, &ny2);
	rw_eb_step_touch(&m, REDWOOD_TOUCH_DOWN, 1u, nx2, ny2, 20ULL, 20000ULL, true, &act);
	assert(!act.consumed);
	rw_eb_step_touch(&m, REDWOOD_TOUCH_UP, 1u, nx2, ny2, 30ULL, 30000ULL, true, &act);
	rw_eb_step_touch(&m, REDWOOD_TOUCH_UP, 0u, nx, ny, 40ULL, 40000ULL, true, &act);
	assert(m.state == RW_EB_STATE_IDLE);

	/* 2. Finger 0 DRAGGING -> Finger 1 lands -> CANCEL + SUPPRESSED, then F0 lifts while F1 holds -> PASSTHROUGH */
	rw_eb_ui_to_norm(RW_EB_ORIENT_PORTRAIT, 1210u, 1200u, &nx, &ny);
	rw_eb_step_touch(&m, REDWOOD_TOUCH_DOWN, 0u, nx, ny, 50ULL, 50000ULL, true, &act);
	rw_eb_ui_to_norm(RW_EB_ORIENT_PORTRAIT, 1170u, 1200u, &nx, &ny);
	rw_eb_step_touch(&m, REDWOOD_TOUCH_MOVE, 0u, nx, ny, 60ULL, 60000ULL, true, &act);
	assert(m.state == RW_EB_STATE_DRAGGING);
	rw_eb_ui_to_norm(RW_EB_ORIENT_PORTRAIT, 500u, 1000u, &nx2, &ny2);
	rw_eb_step_touch(&m, REDWOOD_TOUCH_DOWN, 1u, nx2, ny2, 70ULL, 70000ULL, true, &act);
	assert(!act.consumed && m.state == RW_EB_STATE_SUPPRESSED && m.stats.cancels == 1u);
	rw_eb_step_touch(&m, REDWOOD_TOUCH_UP, 0u, nx, ny, 80ULL, 80000ULL, true, &act);
	assert(act.consumed && m.state == RW_EB_STATE_PASSTHROUGH);
	/* New Finger 0 down while Finger 1 still holding MUST pass through, not be swallowed! */
	rw_eb_step_touch(&m, REDWOOD_TOUCH_DOWN, 0u, nx2, ny2, 90ULL, 90000ULL, true, &act);
	assert(!act.consumed);
	rw_eb_step_touch(&m, REDWOOD_TOUCH_UP, 0u, nx2, ny2, 95ULL, 95000ULL, true, &act);
	rw_eb_step_touch(&m, REDWOOD_TOUCH_UP, 1u, nx2, ny2, 99ULL, 99000ULL, true, &act);
	assert(m.state == RW_EB_STATE_IDLE);

	/* 3. Real touch during in-flight synth swipe aborts synth cleanly */
	{
		struct rw_edgeback_synth_req req = { RW_EB_ORIENT_PORTRAIT, 400u };
		rw_eb_request_test_synth(&m, &req, 1000ULL, &act);
		assert(m.synth_active && act.has_synth_sample);
		rw_eb_step_synth_tick(&m, act.synth_timer_gen, 1100ULL, &act);
		assert(m.synth_active);
		rw_eb_step_touch(&m, REDWOOD_TOUCH_DOWN, 0u, nx2, ny2, 1200ULL, 120000ULL, true, &act);
		assert(!m.synth_active && act.emit_synth_abort_up);
		assert(act.synth_abort_up.type == REDWOOD_TOUCH_UP && act.synth_abort_up.finger == RW_EB_SYNTH_FINGER);
		assert(m.stats.synth_aborted == 1u);
	}
}

static void
test_landscape_double_swipe(void)
{
	struct rw_eb_machine m;
	struct rw_eb_actions act;
	struct rw_edgeback_context ctx = { RW_EB_ABI_VERSION, RW_EB_ORIENT_LANDSCAPE_RIGHT, 0u, 0u };
	uint32_t nx = 0u, ny = 0u;

	step_attached_machine(&m);
	rw_eb_set_context(&m, &ctx, 100ULL, 10000ULL, &act);

	/* 1st swipe in landscape -> LANDSCAPE_HINT, no synth */
	rw_eb_ui_to_norm(RW_EB_ORIENT_LANDSCAPE_RIGHT, 2680u, 600u, &nx, &ny);
	rw_eb_step_touch(&m, REDWOOD_TOUCH_DOWN, 0u, nx, ny, 100ULL, 100000ULL, true, &act);
	rw_eb_ui_to_norm(RW_EB_ORIENT_LANDSCAPE_RIGHT, 2550u, 600u, &nx, &ny);
	rw_eb_step_touch(&m, REDWOOD_TOUCH_MOVE, 0u, nx, ny, 200ULL, 120000ULL, true, &act);
	rw_eb_step_touch(&m, REDWOOD_TOUCH_UP, 0u, nx, ny, 300ULL, 140000ULL, true, &act);
	assert(act.consumed && act.ui_evt_count == 1u && act.ui_evts[0].kind == RW_EB_EVT_LANDSCAPE_HINT);
	assert(!m.synth_active && m.stats.landscape_hints == 1u && m.stats.commits == 0u);

	/* 2nd swipe 600ms later (< 2000ms) -> COMMIT + synth swipe on landscape left edge */
	rw_eb_ui_to_norm(RW_EB_ORIENT_LANDSCAPE_RIGHT, 2680u, 600u, &nx, &ny);
	rw_eb_step_touch(&m, REDWOOD_TOUCH_DOWN, 0u, nx, ny, 400ULL, 740000ULL, true, &act);
	rw_eb_ui_to_norm(RW_EB_ORIENT_LANDSCAPE_RIGHT, 2550u, 600u, &nx, &ny);
	rw_eb_step_touch(&m, REDWOOD_TOUCH_MOVE, 0u, nx, ny, 500ULL, 760000ULL, true, &act);
	rw_eb_step_touch(&m, REDWOOD_TOUCH_UP, 0u, nx, ny, 600ULL, 780000ULL, true, &act);
	assert(m.stats.landscape_confirms == 1u && m.stats.commits == 1u && m.synth_active);
	assert(libredwood_marks_edge(act.synth_sample.x, act.synth_sample.y));
}

static void
test_ui_math_and_blacklist(void)
{
	struct rw_eb_spring s;
	rw_eb_spring_init(&s, 0.0, 520.0, 34.0);
	s.target = 30.0;
	bool settled = false;
	for (int i = 0; i < 240; i++) {
		settled = rw_eb_spring_step(&s, 1.0 / 120.0);
		assert(isfinite(s.pos) && isfinite(s.vel));
		if (settled) break;
	}
	assert(settled && fabs(s.pos - 30.0) < 0.01);

	double d_arm = rw_eb_rubberband_depth(34.0, 34.0, 34.0);
	double d_huge = rw_eb_rubberband_depth(400.0, 34.0, 34.0);
	assert(d_arm > 20.0 && d_huge > d_arm && d_huge < 34.0);

	struct rw_eb_notch_geom ng;
	rw_eb_notch_bezier(405.33, 896.0, true, 450.0, d_arm, 1.0, 1.0, &ng);
	assert(fabs(ng.p0.x - 405.33) < 0.01 && ng.p2.x < 405.33 && ng.p2.x >= 350.0);
	assert(ng.arrow_tip.x < ng.arrow_top.x);

	struct rw_eb_pill_geom pg;
	rw_eb_pill_calc(405.33, 896.0, false, 450.0, 1.0, 1.0, &pg);
	assert(pg.x > 0.0 && pg.x + pg.w < 120.0 && pg.alpha > 0.9);

	/* Liquid Glass capsule: offscreen slide-in, right/left symmetry, armed pop, bounds clamping */
	struct rw_eb_glass_geom gg0, gg1, ggR, ggL, ggArm, ggTiny;
	rw_eb_glass_calc(405.33, 896.0, false, 450.0, 0.0, 0.0, &gg0);
	assert(fabs(gg0.x + gg0.w) < 1e-6 && gg0.content_alpha == 0.0 && gg0.scale > 0.8 && gg0.scale < 0.85);

	rw_eb_glass_calc(405.33, 896.0, false, 450.0, 1.0, 0.0, &gg1);
	assert(fabs(gg1.x - 14.0) < 1e-6 && gg1.content_alpha == 1.0 && fabs(gg1.scale - 1.0) < 1e-6);
	assert(fabs(gg1.corner_radius - gg1.h * 0.5) < 1e-6);

	rw_eb_glass_calc(405.33, 896.0, true, 450.0, 1.0, 0.0, &ggR);
	rw_eb_glass_calc(405.33, 896.0, false, 450.0, 1.0, 0.0, &ggL);
	assert(fabs((405.33 - (ggR.x + ggR.w)) - ggL.x) < 1e-6);
	assert(fabs(ggR.y - ggL.y) < 1e-6 && fabs(ggR.w - ggL.w) < 1e-6);

	rw_eb_glass_calc(405.33, 896.0, true, 450.0, 1.0, 1.0, &ggArm);
	assert(ggArm.w > ggR.w && ggArm.scale > ggR.scale && ggArm.chevron_scale > ggR.chevron_scale);
	assert(ggArm.chevron_dx < 0.0 && ggArm.rim_alpha > ggR.rim_alpha);
	assert(ggArm.content_alpha >= 0.0 && ggArm.content_alpha <= 1.0);

	rw_eb_glass_calc(405.33, 100.0, true, 10.0, 0.8, 0.5, &ggTiny);
	assert(fabs((ggTiny.y + ggTiny.h * 0.5) - 50.0) < 1e-6);

	/* Liquid Glass curved Bezier notch: tight bounding box, mirror symmetry, optical fields, containment */
	rw_eb_glass_notch_calc(405.33, 896.0, true, 450.0, 25.0, 1.0, 0.5, NULL);

	struct rw_eb_glass_notch_geom gn0, gnHalf, gnR, gnL, gnArm, gnClamp, gnTiny;
	rw_eb_glass_notch_calc(405.33, 896.0, false, 450.0, 0.0, 0.0, 0.0, &gn0);
	assert(fabs(gn0.box_x) < 1e-9 && fabs(gn0.box_w - 8.0) < 1e-9);
	assert(fabs(gn0.rim_alpha - 0.50) < 1e-9 && fabs(gn0.sheen_alpha - 0.20) < 1e-9);
	assert(fabs(gn0.glass_alpha) < 1e-9);

	rw_eb_glass_notch_calc(405.33, 896.0, true, 450.0, 3.75, 0.15, 0.0, &gnHalf);
	assert(fabs(gnHalf.glass_alpha - 0.5) < 1e-9);
	assert(fabs(gnHalf.box_w - 10.0) < 1e-9);
	assert(fabs(gnHalf.box_x - (405.33 - 10.0)) < 1e-9);

	rw_eb_glass_notch_calc(405.33, 896.0, true, 450.0, 25.0, 1.0, 0.0, &gnR);
	rw_eb_glass_notch_calc(405.33, 896.0, false, 450.0, 25.0, 1.0, 0.0, &gnL);
	assert(fabs(gnR.glass_alpha - 1.0) < 1e-9 && fabs(gnL.glass_alpha - 1.0) < 1e-9);
	assert(fabs(gnR.box_w - 31.0) < 1e-9 && fabs(gnL.box_w - 31.0) < 1e-9);
	assert(fabs(gnR.box_h - gnL.box_h) < 1e-9 && fabs(gnR.box_y - gnL.box_y) < 1e-9);
	assert(fabs((405.33 - (gnR.box_x + gnR.box_w)) - gnL.box_x) < 1e-9);
	assert(fabs(gnL.box_x) < 1e-9);
	assert(fabs(gnR.box_y - (gnR.notch.p0.y - 4.0)) < 1e-9);
	assert(fabs(gnR.box_h - ceil((gnR.notch.p4.y - gnR.notch.p0.y) + 8.0)) < 1e-9);

	const struct rw_eb_pt ptsR[16] = {
		gnR.notch.p0, gnR.notch.c0a, gnR.notch.c0b, gnR.notch.p1,
		gnR.notch.c1a, gnR.notch.c1b, gnR.notch.p2, gnR.notch.c2a,
		gnR.notch.c2b, gnR.notch.p3, gnR.notch.c3a, gnR.notch.c3b,
		gnR.notch.p4, gnR.notch.arrow_top, gnR.notch.arrow_tip, gnR.notch.arrow_bot,
	};
	const struct rw_eb_pt ptsL[16] = {
		gnL.notch.p0, gnL.notch.c0a, gnL.notch.c0b, gnL.notch.p1,
		gnL.notch.c1a, gnL.notch.c1b, gnL.notch.p2, gnL.notch.c2a,
		gnL.notch.c2b, gnL.notch.p3, gnL.notch.c3a, gnL.notch.c3b,
		gnL.notch.p4, gnL.notch.arrow_top, gnL.notch.arrow_tip, gnL.notch.arrow_bot,
	};
	for (size_t i = 0; i < 16u; i++) {
		assert(fabs((405.33 - ptsR[i].x) - ptsL[i].x) < 1e-9);
		assert(fabs(ptsR[i].y - ptsL[i].y) < 1e-9);
		double lxR = ptsR[i].x - gnR.box_x;
		double lxL = ptsL[i].x - gnL.box_x;
		assert(fabs((gnR.box_w - lxR) - lxL) < 1e-9);
	}

	rw_eb_glass_notch_calc(405.33, 896.0, true, 450.0, 36.0, 1.44, 1.4, &gnArm);
	assert(fabs(gnArm.rim_alpha - 0.84) < 1e-9 && fabs(gnArm.sheen_alpha - 0.32) < 1e-9);
	assert(fabs(gnArm.glass_alpha - 1.0) < 1e-9);
	assert(gnArm.box_w >= 8.0 && gnArm.box_w <= 64.0);

	rw_eb_glass_notch_calc(405.33, 896.0, true, 450.0, 100.0, 1.5, 1.0, &gnClamp);
	assert(fabs(gnClamp.box_w - 62.0) < 1e-9 && gnClamp.box_w <= 64.0);
	assert(fabs(gnClamp.notch.p2.x - (405.33 - 56.0)) < 1e-9);

	/* All 13 Bezier points (p0..p4, c0a..c3b) strictly inside [box_x, box_x + box_w] x [box_y, box_y + box_h] */
	static const double kDepthSweep[] = { 0.0, 0.5, 3.75, 7.5, 18.0, 25.0, 36.0, 56.0, 90.0 };
	static const double kYList[] = { 0.0, 150.0, 450.0, 896.0 };
	for (size_t di = 0; di < sizeof(kDepthSweep) / sizeof(kDepthSweep[0]); di++) {
		for (size_t yi = 0; yi < sizeof(kYList) / sizeof(kYList[0]); yi++) {
			for (int side = 0; side < 2; side++) {
				struct rw_eb_glass_notch_geom g;
				double dp = kDepthSweep[di];
				rw_eb_glass_notch_calc(896.0, 405.33, side != 0, kYList[yi],
				    dp, rw_eb_clamp_d(dp / 25.0, 0.0, 1.5), 1.0, &g);
				const struct rw_eb_pt bpts[13] = {
					g.notch.p0, g.notch.c0a, g.notch.c0b, g.notch.p1,
					g.notch.c1a, g.notch.c1b, g.notch.p2, g.notch.c2a,
					g.notch.c2b, g.notch.p3, g.notch.c3a, g.notch.c3b,
					g.notch.p4,
				};
				for (size_t k = 0; k < 13u; k++) {
					assert(bpts[k].x >= g.box_x - 1e-9 && bpts[k].x <= g.box_x + g.box_w + 1e-9);
					assert(bpts[k].y >= g.box_y - 1e-9 && bpts[k].y <= g.box_y + g.box_h + 1e-9);
				}
				if (dp >= 7.5) {
					const struct rw_eb_pt apts[3] = {
						g.notch.arrow_top, g.notch.arrow_tip, g.notch.arrow_bot,
					};
					for (size_t k = 0; k < 3u; k++) {
						assert(apts[k].x >= g.box_x - 1e-9 && apts[k].x <= g.box_x + g.box_w + 1e-9);
						assert(apts[k].y >= g.box_y - 1e-9 && apts[k].y <= g.box_y + g.box_h + 1e-9);
					}
				}
			}
		}
	}

	rw_eb_glass_notch_calc(405.33, 100.0, false, 10.0, 20.0, 0.8, 0.5, &gnTiny);
	assert(fabs(((gnTiny.notch.p0.y + gnTiny.notch.p4.y) * 0.5) - 50.0) < 1e-9);
	assert(gnTiny.notch.p0.x >= gnTiny.box_x - 1e-9 && gnTiny.notch.p2.x <= gnTiny.box_x + gnTiny.box_w + 1e-9);

	const char *bl =
	    "# Comment line\r\n"
	    "  com.tencent.xin  # WeChat\n"
	    "com.miHoYo.GenshinImpact\n"
	    "\n";
	assert(rw_eb_blacklist_contains(bl, "com.tencent.xin"));
	assert(rw_eb_blacklist_contains(bl, "com.miHoYo.GenshinImpact"));
	assert(!rw_eb_blacklist_contains(bl, "com.tencent.xin.helper"));
	assert(!rw_eb_blacklist_contains(bl, "com.apple.Preferences"));

	/* Canvas orientation layout: Portrait window rotated for all 4 orientations vs pre-rotated window */
	struct rw_eb_canvas_layout cl;
	rw_eb_calc_canvas_layout(405.33, 896.0, RW_EB_ORIENT_PORTRAIT, &cl);
	assert(fabs(cl.logical_w - 405.33) < 0.01 && fabs(cl.logical_h - 896.0) < 0.01 && fabs(cl.angle_rad) < 1e-6);

	rw_eb_calc_canvas_layout(405.33, 896.0, RW_EB_ORIENT_UPSIDE_DOWN, &cl);
	assert(fabs(cl.logical_w - 405.33) < 0.01 && fabs(cl.logical_h - 896.0) < 0.01 && fabs(cl.angle_rad - RW_EB_PI) < 1e-6);

	rw_eb_calc_canvas_layout(405.33, 896.0, RW_EB_ORIENT_LANDSCAPE_RIGHT, &cl);
	assert(fabs(cl.logical_w - 896.0) < 0.01 && fabs(cl.logical_h - 405.33) < 0.01 && fabs(cl.angle_rad - RW_EB_PI_2) < 1e-6);

	rw_eb_calc_canvas_layout(405.33, 896.0, RW_EB_ORIENT_LANDSCAPE_LEFT, &cl);
	assert(fabs(cl.logical_w - 896.0) < 0.01 && fabs(cl.logical_h - 405.33) < 0.01 && fabs(cl.angle_rad + RW_EB_PI_2) < 1e-6);

	rw_eb_calc_canvas_layout(896.0, 405.33, RW_EB_ORIENT_LANDSCAPE_RIGHT, &cl);
	assert(fabs(cl.logical_w - 896.0) < 0.01 && fabs(cl.logical_h - 405.33) < 0.01 && fabs(cl.angle_rad) < 1e-6);
}

static void
test_single_frame_pending_to_armed_leap(void)
{
	struct rw_eb_machine m;
	struct rw_eb_actions act;
	uint32_t nx = 0u, ny = 0u;

	step_attached_machine(&m);
	m.cfg.edge_mask = RW_EB_EDGE_BOTH;
	rw_eb_ui_to_norm(RW_EB_ORIENT_PORTRAIT, 6u, 1400u, &nx, &ny);
	rw_eb_step_touch(&m, REDWOOD_TOUCH_DOWN, 0u, nx, ny, 1000ULL, 100000ULL, true, &act);
	assert(act.consumed && m.state == RW_EB_STATE_PENDING);

	/* Single jump inward >= arm_dist (120px >= 102px) emits BOTH START + ARMED and fires haptic */
	rw_eb_ui_to_norm(RW_EB_ORIENT_PORTRAIT, 126u, 1404u, &nx, &ny);
	rw_eb_step_touch(&m, REDWOOD_TOUCH_MOVE, 0u, nx, ny, 2000ULL, 108000ULL, true, &act);
	assert(act.consumed && m.state == RW_EB_STATE_ARMED);
	assert(act.ui_evt_count == 2u);
	assert(act.ui_evts[0].kind == RW_EB_EVT_START && act.ui_evts[0].side == RW_EB_EDGE_LEFT);
	assert(act.ui_evts[1].kind == RW_EB_EVT_ARMED && act.ui_evts[1].armed == 1u);
	assert(act.haptic_peak > 0u);
}

static void
test_default_right_edge_preserves_native_left(void)
{
	struct rw_eb_machine m;
	struct rw_eb_actions act;
	uint32_t nx = 0u, ny = 0u;

	step_attached_machine(&m);
	assert(m.cfg.edge_mask == RW_EB_EDGE_RIGHT);

	/* Under default Right-Edge Only mode, left-edge swipe passes through immediately (0 delay) */
	rw_eb_ui_to_norm(RW_EB_ORIENT_PORTRAIT, 8u, 1200u, &nx, &ny);
	rw_eb_step_touch(&m, REDWOOD_TOUCH_DOWN, 0u, nx, ny, 100ULL, 10000ULL, true, &act);
	assert(!act.consumed && act.flush_count == 0u && act.ui_evt_count == 0u);
	assert(m.state == RW_EB_STATE_PASSTHROUGH);

	rw_eb_ui_to_norm(RW_EB_ORIENT_PORTRAIT, 130u, 1200u, &nx, &ny);
	rw_eb_step_touch(&m, REDWOOD_TOUCH_MOVE, 0u, nx, ny, 200ULL, 20000ULL, true, &act);
	assert(!act.consumed && act.ui_evt_count == 0u);

	rw_eb_step_touch(&m, REDWOOD_TOUCH_UP, 0u, nx, ny, 300ULL, 30000ULL, true, &act);
	assert(!act.consumed && m.state == RW_EB_STATE_IDLE);
	assert(m.stats.commits == 0u && !m.synth_active);

	/* Switching to RW_EB_EDGE_BOTH allows left-edge swipe commit cleanly */
	m.cfg.edge_mask = RW_EB_EDGE_BOTH;
	rw_eb_ui_to_norm(RW_EB_ORIENT_PORTRAIT, 8u, 1200u, &nx, &ny);
	rw_eb_step_touch(&m, REDWOOD_TOUCH_DOWN, 0u, nx, ny, 400ULL, 40000ULL, true, &act);
	assert(act.consumed && m.state == RW_EB_STATE_PENDING);
	rw_eb_ui_to_norm(RW_EB_ORIENT_PORTRAIT, 130u, 1200u, &nx, &ny);
	rw_eb_step_touch(&m, REDWOOD_TOUCH_MOVE, 0u, nx, ny, 500ULL, 60000ULL, true, &act);
	assert(act.consumed && m.state == RW_EB_STATE_ARMED);
	rw_eb_step_touch(&m, REDWOOD_TOUCH_UP, 0u, nx, ny, 600ULL, 80000ULL, true, &act);
	assert(act.consumed && m.stats.commits == 1u && m.synth_active);
}

static void
test_480hz_high_rate_pending_and_velocity(void)
{
	struct rw_eb_machine m;
	struct rw_eb_actions act;
	uint32_t nx = 0u, ny = 0u;

	/* 1. 480Hz (2ms/frame) jitter inside PENDING for 84ms (<95ms), then swipe inward -> MUST commit */
	step_attached_machine(&m);
	uint64_t t_us = 100000ULL;
	uint64_t t_mach = 1000ULL;
	rw_eb_ui_to_norm(RW_EB_ORIENT_PORTRAIT, 1210u, 1500u, &nx, &ny);
	rw_eb_step_touch(&m, REDWOOD_TOUCH_DOWN, 0u, nx, ny, t_mach, t_us, true, &act);
	assert(act.consumed && m.state == RW_EB_STATE_PENDING);
	for (uint32_t i = 1u; i <= 42u; i++) {
		t_us += 2000ULL;
		t_mach += 48ULL;
		uint32_t jx = 1210u - (i % 5u) * 2u;
		uint32_t jy = 1500u + (i % 3u) * 2u;
		rw_eb_ui_to_norm(RW_EB_ORIENT_PORTRAIT, jx, jy, &nx, &ny);
		rw_eb_step_touch(&m, REDWOOD_TOUCH_MOVE, 0u, nx, ny, t_mach, t_us, true, &act);
		assert(act.consumed && m.state == RW_EB_STATE_PENDING && m.stats.flushed_timeout == 0u);
	}
	assert(m.pending_len == RW_EB_PENDING_BUF_CAP);
	t_us += 2000ULL;
	t_mach += 48ULL;
	rw_eb_ui_to_norm(RW_EB_ORIENT_PORTRAIT, 1170u, 1504u, &nx, &ny);
	rw_eb_step_touch(&m, REDWOOD_TOUCH_MOVE, 0u, nx, ny, t_mach, t_us, true, &act);
	assert(act.consumed && m.state == RW_EB_STATE_DRAGGING);
	t_us += 14000ULL;
	rw_eb_ui_to_norm(RW_EB_ORIENT_PORTRAIT, 1085u, 1506u, &nx, &ny);
	rw_eb_step_touch(&m, REDWOOD_TOUCH_MOVE, 0u, nx, ny, t_mach + 336ULL, t_us, true, &act);
	assert(act.consumed && m.state == RW_EB_STATE_ARMED);
	rw_eb_step_touch(&m, REDWOOD_TOUCH_UP, 0u, nx, ny, t_mach + 384ULL, t_us + 2000ULL, true, &act);
	assert(act.consumed && m.stats.commits == 1u && m.stats.flushed_timeout == 0u);

	/* 2. 480Hz slow hold >= 95ms -> clean elapsed flush keeping DOWN[0] + latest MOVE */
	step_attached_machine(&m);
	t_us = 200000ULL;
	t_mach = 5000ULL;
	rw_eb_ui_to_norm(RW_EB_ORIENT_PORTRAIT, 1210u, 1500u, &nx, &ny);
	rw_eb_step_touch(&m, REDWOOD_TOUCH_DOWN, 0u, nx, ny, t_mach, t_us, true, &act);
	bool elapsed_flushed = false;
	for (uint32_t i = 1u; i <= 50u; i++) {
		t_us += 2000ULL;
		t_mach += 48ULL;
		rw_eb_ui_to_norm(RW_EB_ORIENT_PORTRAIT, 1206u, 1500u + (i % 4u), &nx, &ny);
		rw_eb_step_touch(&m, REDWOOD_TOUCH_MOVE, 0u, nx, ny, t_mach, t_us, true, &act);
		if (!act.consumed) {
			assert(act.flush_count == RW_EB_PENDING_BUF_CAP);
			assert(act.flush_buf[0].type == REDWOOD_TOUCH_DOWN && act.flush_buf[0].time_mach == 5000ULL);
			assert(m.state == RW_EB_STATE_PASSTHROUGH && m.stats.flushed_timeout == 1u);
			elapsed_flushed = true;
			break;
		}
	}
	assert(elapsed_flushed);
	rw_eb_step_touch(&m, REDWOOD_TOUCH_UP, 0u, nx, ny, t_mach + 48ULL, t_us + 2000ULL, true, &act);
	assert(m.state == RW_EB_STATE_IDLE);

	/* 3. 480Hz drag + 4px outward jitter on final 2ms frame -> still COMMIT (smoothed over >=12ms window) */
	step_attached_machine(&m);
	t_us = 300000ULL;
	rw_eb_ui_to_norm(RW_EB_ORIENT_PORTRAIT, 1210u, 1500u, &nx, &ny);
	rw_eb_step_touch(&m, REDWOOD_TOUCH_DOWN, 0u, nx, ny, 100ULL, t_us, true, &act);
	uint32_t x = 1210u;
	for (uint32_t i = 1u; i <= 20u; i++) {
		t_us += 2000ULL;
		x -= 6u; /* steady inward 3000 px/s -> ends at x=1090 (dx_in=120 >= arm_px=102) */
		rw_eb_ui_to_norm(RW_EB_ORIENT_PORTRAIT, x, 1500u, &nx, &ny);
		rw_eb_step_touch(&m, REDWOOD_TOUCH_MOVE, 0u, nx, ny, 100ULL + i * 48ULL, t_us, true, &act);
	}
	assert(m.state == RW_EB_STATE_ARMED);
	/* Final 2ms lift noise: -4px outward (-2000 px/s instantaneous if using 2ms, but >+1500 px/s over 14ms) */
	t_us += 2000ULL;
	rw_eb_ui_to_norm(RW_EB_ORIENT_PORTRAIT, x + 4u, 1500u, &nx, &ny);
	rw_eb_step_touch(&m, REDWOOD_TOUCH_MOVE, 0u, nx, ny, 2000ULL, t_us, true, &act);
	rw_eb_step_touch(&m, REDWOOD_TOUCH_UP, 0u, nx, ny, 2048ULL, t_us + 2000ULL, true, &act);
	assert(m.stats.commits == 1u && m.stats.cancels == 0u);

	/* 4. Genuine 480Hz outward flick (-36px over 16ms) while armed -> MUST cancel */
	step_attached_machine(&m);
	t_us = 500000ULL;
	rw_eb_ui_to_norm(RW_EB_ORIENT_PORTRAIT, 1210u, 1500u, &nx, &ny);
	rw_eb_step_touch(&m, REDWOOD_TOUCH_DOWN, 0u, nx, ny, 10ULL, t_us, true, &act);
	for (uint32_t i = 1u; i <= 15u; i++) {
		t_us += 2000ULL;
		rw_eb_ui_to_norm(RW_EB_ORIENT_PORTRAIT, 1210u - i * 8u, 1500u, &nx, &ny);
		rw_eb_step_touch(&m, REDWOOD_TOUCH_MOVE, 0u, nx, ny, 10ULL + i * 48ULL, t_us, true, &act);
	}
	assert(m.state == RW_EB_STATE_ARMED);
	for (uint32_t i = 1u; i <= 8u; i++) {
		t_us += 2000ULL;
		rw_eb_ui_to_norm(RW_EB_ORIENT_PORTRAIT, 1090u + i * 4u, 1500u, &nx, &ny);
		rw_eb_step_touch(&m, REDWOOD_TOUCH_MOVE, 0u, nx, ny, 800ULL + i * 48ULL, t_us, true, &act);
	}
	assert(m.state == RW_EB_STATE_ARMED); /* still within hysteresis (dx=88 > 66) */
	rw_eb_step_touch(&m, REDWOOD_TOUCH_UP, 0u, nx, ny, 1300ULL, t_us + 2000ULL, true, &act);
	assert(m.stats.cancels == 1u && m.stats.commits == 0u && !m.synth_active);
}

static void
test_stale_timer_generation_races(void)
{
	struct rw_eb_machine m;
	struct rw_eb_actions act;
	uint32_t nx = 0u, ny = 0u;

	step_attached_machine(&m);
	rw_eb_ui_to_norm(RW_EB_ORIENT_PORTRAIT, 1210u, 1200u, &nx, &ny);

	/* Touch 1 creates stale_gen then lifts cleanly */
	rw_eb_step_touch(&m, REDWOOD_TOUCH_DOWN, 0u, nx, ny, 100ULL, 100000ULL, true, &act);
	uint32_t stale_gen = act.pending_timer_gen;
	assert(act.arm_pending_timer && stale_gen != 0u);
	rw_eb_step_touch(&m, REDWOOD_TOUCH_UP, 0u, nx, ny, 200ULL, 110000ULL, true, &act);
	assert(m.state == RW_EB_STATE_IDLE);

	/* Touch 2 enters PENDING just 0.5ms later with cur_gen */
	rw_eb_step_touch(&m, REDWOOD_TOUCH_DOWN, 0u, nx, ny, 250ULL, 110500ULL, true, &act);
	uint32_t cur_gen = act.pending_timer_gen;
	assert(cur_gen != stale_gen && m.state == RW_EB_STATE_PENDING);

	/* Stale callback arrives late -> MUST be ignored */
	rw_eb_step_pending_timeout(&m, stale_gen, 300000ULL, &act);
	assert(act.flush_count == 0u && m.state == RW_EB_STATE_PENDING);

	/* Early callback for cur_gen at +40ms -> re-arms remaining >= 55ms, does NOT flush */
	rw_eb_step_pending_timeout(&m, cur_gen, 150500ULL, &act);
	assert(act.flush_count == 0u && act.arm_pending_timer && act.pending_timer_gen == cur_gen);
	assert(act.pending_timer_ms >= 55u && m.state == RW_EB_STATE_PENDING);

	/* Real deadline after 95ms -> flushes cleanly */
	rw_eb_step_pending_timeout(&m, cur_gen, 210000ULL, &act);
	assert(act.flush_count == 1u && m.state == RW_EB_STATE_PASSTHROUGH);
	rw_eb_step_touch(&m, REDWOOD_TOUCH_UP, 0u, nx, ny, 400ULL, 220000ULL, true, &act);
	assert(m.state == RW_EB_STATE_IDLE);

	/* Synth timer race: stale synth_gen from aborted synth MUST be ignored by synth 2 */
	struct rw_edgeback_synth_req req = { RW_EB_ORIENT_PORTRAIT, 380u };
	rw_eb_request_test_synth(&m, &req, 1000ULL, &act);
	uint32_t stale_sgen = act.synth_timer_gen;
	rw_eb_ui_to_norm(RW_EB_ORIENT_PORTRAIT, 600u, 1200u, &nx, &ny);
	rw_eb_step_touch(&m, REDWOOD_TOUCH_DOWN, 0u, nx, ny, 1100ULL, 300000ULL, true, &act);
	assert(!m.synth_active && act.emit_synth_abort_up);
	rw_eb_step_touch(&m, REDWOOD_TOUCH_UP, 0u, nx, ny, 1200ULL, 310000ULL, true, &act);

	rw_eb_request_test_synth(&m, &req, 1300ULL, &act);
	uint32_t cur_sgen = act.synth_timer_gen;
	assert(m.synth_active && cur_sgen != stale_sgen);
	rw_eb_step_synth_tick(&m, stale_sgen, 1400ULL, &act);
	assert(!act.has_synth_sample && m.synth_step == 0u);
	for (uint32_t k = 0u; k <= RW_EB_SYNTH_STEPS; k++) {
		rw_eb_step_synth_tick(&m, cur_sgen, 1500ULL + k * 100ULL, &act);
		cur_sgen = act.synth_timer_gen;
	}
	assert(!m.synth_active && act.synth_sample.type == REDWOOD_TOUCH_UP);
}

static void
test_panel_off_mid_gesture_and_duplicate_down(void)
{
	struct rw_eb_machine m;
	struct rw_eb_actions act;
	uint32_t nx = 0u, ny = 0u;

	/* 1. Power button pressed while finger is ARMED -> UP during SCREEN_OFF must CANCEL (0 haptic, 0 synth) */
	step_attached_machine(&m);
	rw_eb_ui_to_norm(RW_EB_ORIENT_PORTRAIT, 1210u, 1400u, &nx, &ny);
	rw_eb_step_touch(&m, REDWOOD_TOUCH_DOWN, 0u, nx, ny, 10ULL, 100000ULL, true, &act);
	rw_eb_ui_to_norm(RW_EB_ORIENT_PORTRAIT, 1090u, 1400u, &nx, &ny);
	rw_eb_step_touch(&m, REDWOOD_TOUCH_MOVE, 0u, nx, ny, 20ULL, 120000ULL, true, &act);
	assert(m.state == RW_EB_STATE_ARMED);
	m.ctx.flags |= RW_EB_CTX_SCREEN_OFF;
	rw_eb_step_touch(&m, REDWOOD_TOUCH_UP, 0u, nx, ny, 30ULL, 140000ULL, true, &act);
	assert(act.consumed && m.state == RW_EB_STATE_IDLE);
	assert(act.ui_evt_count == 1u && act.ui_evts[0].kind == RW_EB_EVT_CANCEL);
	assert(act.haptic_peak == 0u && !m.synth_active && m.stats.commits == 0u);

	/* 2. Synchronous SCREEN_OFF during PENDING + MOVE -> flushes cleanly without starting gesture */
	m.ctx.flags = 0u;
	rw_eb_ui_to_norm(RW_EB_ORIENT_PORTRAIT, 1210u, 1400u, &nx, &ny);
	rw_eb_step_touch(&m, REDWOOD_TOUCH_DOWN, 0u, nx, ny, 40ULL, 200000ULL, true, &act);
	assert(m.state == RW_EB_STATE_PENDING);
	m.ctx.flags |= RW_EB_CTX_SCREEN_OFF;
	rw_eb_ui_to_norm(RW_EB_ORIENT_PORTRAIT, 1170u, 1400u, &nx, &ny);
	rw_eb_step_touch(&m, REDWOOD_TOUCH_MOVE, 0u, nx, ny, 50ULL, 210000ULL, true, &act);
	assert(!act.consumed && act.flush_count == 1u && m.state == RW_EB_STATE_PASSTHROUGH);
	m.ctx.flags = 0u;
	rw_eb_step_touch(&m, REDWOOD_TOUCH_UP, 0u, nx, ny, 60ULL, 220000ULL, true, &act);
	assert(m.state == RW_EB_STATE_IDLE);

	/* 3. Duplicate DOWN on active_finger during PENDING / ARMED / SUPPRESSED must never commit */
	rw_eb_ui_to_norm(RW_EB_ORIENT_PORTRAIT, 1210u, 1400u, &nx, &ny);
	rw_eb_step_touch(&m, REDWOOD_TOUCH_DOWN, 0u, nx, ny, 70ULL, 300000ULL, true, &act);
	assert(m.state == RW_EB_STATE_PENDING);
	rw_eb_step_touch(&m, REDWOOD_TOUCH_DOWN, 0u, nx, ny, 75ULL, 305000ULL, true, &act);
	assert(!act.consumed && act.flush_count == 0u && m.pending_len == 0u && m.state == RW_EB_STATE_PASSTHROUGH);
	rw_eb_step_touch(&m, REDWOOD_TOUCH_UP, 0u, nx, ny, 80ULL, 310000ULL, true, &act);
	assert(m.state == RW_EB_STATE_IDLE);

	rw_eb_ui_to_norm(RW_EB_ORIENT_PORTRAIT, 1210u, 1400u, &nx, &ny);
	rw_eb_step_touch(&m, REDWOOD_TOUCH_DOWN, 0u, nx, ny, 90ULL, 400000ULL, true, &act);
	rw_eb_ui_to_norm(RW_EB_ORIENT_PORTRAIT, 1080u, 1400u, &nx, &ny);
	rw_eb_step_touch(&m, REDWOOD_TOUCH_MOVE, 0u, nx, ny, 100ULL, 420000ULL, true, &act);
	assert(m.state == RW_EB_STATE_ARMED);
	rw_eb_step_touch(&m, REDWOOD_TOUCH_DOWN, 0u, nx, ny, 105ULL, 425000ULL, true, &act);
	assert(!act.consumed && m.state == RW_EB_STATE_PASSTHROUGH);
	assert(m.stats.commits == 0u && m.stats.cancels == 2u);
	rw_eb_step_touch(&m, REDWOOD_TOUCH_UP, 0u, nx, ny, 110ULL, 430000ULL, true, &act);
	assert(m.state == RW_EB_STATE_IDLE);
}

static void
test_config_change_and_exclusions(void)
{
	struct rw_eb_machine m;
	struct rw_eb_actions act;
	uint32_t nx = 0u, ny = 0u;

	/* 1. rw_eb_set_config switching off active edge cancels drag; enabled=0 aborts active synth */
	step_attached_machine(&m);
	rw_eb_ui_to_norm(RW_EB_ORIENT_PORTRAIT, 1210u, 1500u, &nx, &ny);
	rw_eb_step_touch(&m, REDWOOD_TOUCH_DOWN, 0u, nx, ny, 10ULL, 100000ULL, true, &act);
	rw_eb_ui_to_norm(RW_EB_ORIENT_PORTRAIT, 1160u, 1500u, &nx, &ny);
	rw_eb_step_touch(&m, REDWOOD_TOUCH_MOVE, 0u, nx, ny, 20ULL, 110000ULL, true, &act);
	assert(m.state == RW_EB_STATE_DRAGGING);

	struct rw_edgeback_config c2 = rw_eb_config_default();
	c2.edge_mask = RW_EB_EDGE_LEFT;
	rw_eb_set_config(&m, &c2, 30ULL, 120000ULL, &act);
	assert(m.state == RW_EB_STATE_SUPPRESSED && act.ui_evt_count == 1u && act.ui_evts[0].kind == RW_EB_EVT_CANCEL);
	rw_eb_step_touch(&m, REDWOOD_TOUCH_UP, 0u, nx, ny, 40ULL, 130000ULL, true, &act);
	assert(m.state == RW_EB_STATE_IDLE);

	struct rw_edgeback_synth_req req = { RW_EB_ORIENT_PORTRAIT, 380u };
	rw_eb_request_test_synth(&m, &req, 50ULL, &act);
	assert(m.synth_active);
	c2.enabled = 0u;
	rw_eb_set_config(&m, &c2, 60ULL, 140000ULL, &act);
	assert(!m.synth_active && act.emit_synth_abort_up);

	/* 2. Top exclusion (<14%) and 3-tier bottom exclusion (12% / 22% / 40%) */
	step_attached_machine(&m);
	rw_eb_ui_to_norm(RW_EB_ORIENT_PORTRAIT, 1210u, 200u, &nx, &ny);
	rw_eb_step_touch(&m, REDWOOD_TOUCH_DOWN, 0u, nx, ny, 70ULL, 200000ULL, true, &act);
	assert(!act.consumed);
	rw_eb_step_touch(&m, REDWOOD_TOUCH_UP, 0u, nx, ny, 80ULL, 210000ULL, true, &act);

	m.cfg.bottom_exclude_permille = 400u; /* > 60% Y (1612px) excluded */
	rw_eb_ui_to_norm(RW_EB_ORIENT_PORTRAIT, 1210u, 1750u, &nx, &ny);
	rw_eb_step_touch(&m, REDWOOD_TOUCH_DOWN, 0u, nx, ny, 90ULL, 220000ULL, true, &act);
	assert(!act.consumed);
	rw_eb_step_touch(&m, REDWOOD_TOUCH_UP, 0u, nx, ny, 100ULL, 230000ULL, true, &act);

	/* 3. Landscape OFF vs IMMEDIATE, haptic levels, accept_synth_input, finger 9 test-synth collision */
	struct rw_edgeback_context lctx = { RW_EB_ABI_VERSION, RW_EB_ORIENT_LANDSCAPE_LEFT, 0u, 0u };
	rw_eb_set_context(&m, &lctx, 110ULL, 240000ULL, &act);
	m.cfg.landscape_mode = RW_EB_LANDSCAPE_OFF;
	rw_eb_ui_to_norm(RW_EB_ORIENT_LANDSCAPE_LEFT, 2680u, 600u, &nx, &ny);
	rw_eb_step_touch(&m, REDWOOD_TOUCH_DOWN, 0u, nx, ny, 120ULL, 250000ULL, true, &act);
	assert(!act.consumed);
	rw_eb_step_touch(&m, REDWOOD_TOUCH_UP, 0u, nx, ny, 130ULL, 260000ULL, true, &act);

	m.cfg.landscape_mode = RW_EB_LANDSCAPE_IMMEDIATE;
	m.cfg.haptic_strength = RW_EB_HAPTIC_CRISP;
	rw_eb_step_touch(&m, REDWOOD_TOUCH_DOWN, 0u, nx, ny, 140ULL, 270000ULL, true, &act);
	rw_eb_ui_to_norm(RW_EB_ORIENT_LANDSCAPE_LEFT, 2550u, 600u, &nx, &ny);
	rw_eb_step_touch(&m, REDWOOD_TOUCH_MOVE, 0u, nx, ny, 150ULL, 290000ULL, true, &act);
	assert(m.state == RW_EB_STATE_ARMED && act.haptic_peak == 27000u);
	rw_eb_step_touch(&m, REDWOOD_TOUCH_UP, 0u, nx, ny, 160ULL, 310000ULL, true, &act);
	assert(m.stats.commits == 1u && m.synth_active);

	/* Physical finger 9 down blocks rw_eb_request_test_synth to prevent finger-9 collision */
	step_attached_machine(&m);
	rw_eb_ui_to_norm(RW_EB_ORIENT_PORTRAIT, 600u, 1200u, &nx, &ny);
	rw_eb_step_touch(&m, REDWOOD_TOUCH_DOWN, RW_EB_SYNTH_FINGER, nx, ny, 170ULL, 320000ULL, true, &act);
	assert(!act.consumed && (m.hw_down_mask & (1u << RW_EB_SYNTH_FINGER)) != 0u);
	rw_eb_request_test_synth(&m, &req, 180ULL, &act);
	assert(!m.synth_active && !act.has_synth_sample);
	rw_eb_step_touch(&m, REDWOOD_TOUCH_UP, RW_EB_SYNTH_FINGER, nx, ny, 190ULL, 330000ULL, true, &act);
	assert(m.state == RW_EB_STATE_IDLE);

	/* Detaching UI mid-PENDING flushes buffered events cleanly */
	rw_eb_ui_to_norm(RW_EB_ORIENT_PORTRAIT, 1210u, 1400u, &nx, &ny);
	rw_eb_step_touch(&m, REDWOOD_TOUCH_DOWN, 0u, nx, ny, 200ULL, 400000ULL, true, &act);
	assert(m.state == RW_EB_STATE_PENDING);
	rw_eb_set_ui_attached(&m, false, 410000ULL, &act);
	assert(act.flush_count == 1u && m.state == RW_EB_STATE_PASSTHROUGH);
	rw_eb_step_touch(&m, REDWOOD_TOUCH_UP, 0u, nx, ny, 210ULL, 420000ULL, true, &act);
	assert(m.state == RW_EB_STATE_IDLE);
}

static uint32_t
fuzz_rng(uint32_t *state)
{
	uint32_t x = *state;
	x ^= x << 13;
	x ^= x >> 17;
	x ^= x << 5;
	*state = x;
	return x;
}

static void
fuzz_bb_apply_sample(uint32_t type, uint32_t finger, uint32_t x, uint32_t y,
    uint32_t *bb_down_mask, uint64_t *bb_events, bool strict_pairing)
{
	assert(finger < RW_EB_MAX_HW_FINGERS);
	assert(x <= 65535u && y <= 65535u);
	assert(type >= REDWOOD_TOUCH_DOWN && type <= REDWOOD_TOUCH_UP);
	if (strict_pairing) {
		if (type == REDWOOD_TOUCH_DOWN) {
			assert((*bb_down_mask & (1u << finger)) == 0u);
		} else if (type == REDWOOD_TOUCH_UP) {
			assert((*bb_down_mask & (1u << finger)) != 0u);
		}
	}
	if (type == REDWOOD_TOUCH_DOWN) {
		*bb_down_mask |= (1u << finger);
	} else if (type == REDWOOD_TOUCH_UP) {
		*bb_down_mask &= ~(1u << finger);
	}
	(*bb_events)++;
}

static void
fuzz_replay_kernel_pipeline(const struct rw_eb_actions *act, bool is_touch,
    uint32_t type, uint32_t finger, uint32_t x, uint32_t y,
    uint32_t *bb_down_mask, uint64_t *bb_events, bool strict_pairing)
{
	assert(act->flush_count <= (RW_EB_PENDING_BUF_CAP + 2u));
	assert(act->ui_evt_count <= 2u);
	if (act->emit_synth_abort_up) {
		fuzz_bb_apply_sample(act->synth_abort_up.type, act->synth_abort_up.finger,
		    act->synth_abort_up.x, act->synth_abort_up.y, bb_down_mask, bb_events, strict_pairing);
	}
	for (uint32_t i = 0u; i < act->flush_count; i++) {
		fuzz_bb_apply_sample(act->flush_buf[i].type, act->flush_buf[i].finger,
		    act->flush_buf[i].x, act->flush_buf[i].y, bb_down_mask, bb_events, strict_pairing);
	}
	if (is_touch && !act->consumed) {
		fuzz_bb_apply_sample(type, finger, x > 65535u ? 65535u : x,
		    y > 65535u ? 65535u : y, bb_down_mask, bb_events, strict_pairing);
	}
	if (act->has_synth_sample) {
		fuzz_bb_apply_sample(act->synth_sample.type, act->synth_sample.finger,
		    act->synth_sample.x, act->synth_sample.y, bb_down_mask, bb_events, strict_pairing);
	}
}

static void
test_fuzz_100k_touch_pairing_invariant(void)
{
	struct rw_eb_machine m;
	struct rw_eb_actions act;
	uint32_t rng = 0xCAFEBABEu;
	uint32_t bb_down_mask = 0u;
	uint64_t bb_events = 0ULL;
	struct { bool down; uint32_t x; uint32_t y; } hw[RW_EB_MAX_HW_FINGERS];
	uint32_t tracked_pgen = 0u, tracked_sgen = 0u;
	uint64_t t_us = 100000ULL, t_mach = 10000ULL;

	memset(hw, 0, sizeof(hw));
	step_attached_machine(&m);

	/* Pass 1: 100,000 steps of realistic multi-finger + timer + context + synth concurrency */
	for (uint32_t step = 0u; step < 100000u; step++) {
		uint32_t op = fuzz_rng(&rng) % 100u;
		t_us += (fuzz_rng(&rng) % 3u == 0u) ? 2000ULL : (500u + (fuzz_rng(&rng) % 18000u));
		t_mach += 48ULL;

		if (op < 74u) {
			/* Hardware touch packet with guaranteed DOWN..UP lifecycle per finger */
			uint32_t f = fuzz_rng(&rng) % RW_EB_MAX_HW_FINGERS;
			uint32_t type, x, y;
			if (!hw[f].down) {
				type = REDWOOD_TOUCH_DOWN;
				uint32_t zone = fuzz_rng(&rng) % 10u;
				x = (zone < 4u) ? (64000u + (fuzz_rng(&rng) % 1536u)) :
				    (zone < 6u) ? (fuzz_rng(&rng) % 1500u) : (fuzz_rng(&rng) % 65536u);
				y = fuzz_rng(&rng) % 65536u;
				hw[f].down = true;
			} else if ((fuzz_rng(&rng) % 5u) == 0u) {
				type = REDWOOD_TOUCH_UP;
				x = hw[f].x;
				y = hw[f].y;
				hw[f].down = false;
			} else {
				type = REDWOOD_TOUCH_MOVE;
				int32_t dx = (int32_t)(fuzz_rng(&rng) % 12000u) - 6000;
				int32_t dy = (int32_t)(fuzz_rng(&rng) % 4000u) - 2000;
				int32_t nx = (int32_t)hw[f].x + dx;
				int32_t ny = (int32_t)hw[f].y + dy;
				x = (uint32_t)rw_eb_clamp_i32(nx, 0, 65535);
				y = (uint32_t)rw_eb_clamp_i32(ny, 0, 65535);
			}
			hw[f].x = x;
			hw[f].y = y;

			/* Occasionally simulate synchronous panel-off during redwood_edgeback_filter */
			bool sync_poff = (fuzz_rng(&rng) % 64u) == 0u;
			bool saved_poff = (m.ctx.flags & RW_EB_CTX_SCREEN_OFF) != 0u;
			if (sync_poff) m.ctx.flags |= RW_EB_CTX_SCREEN_OFF;

			rw_eb_step_touch(&m, type, f, x, y, t_mach, t_us, true, &act);

			if (sync_poff && !saved_poff) m.ctx.flags &= ~RW_EB_CTX_SCREEN_OFF;
			fuzz_replay_kernel_pipeline(&act, true, type, f, x, y, &bb_down_mask, &bb_events, true);
		} else if (op < 84u) {
			/* Timer timeout (either current tracked generation or intentionally stale) */
			uint32_t g = ((fuzz_rng(&rng) % 3u) == 0u) ? (tracked_pgen ^ 0x55u) : tracked_pgen;
			rw_eb_step_pending_timeout(&m, g, t_us, &act);
			fuzz_replay_kernel_pipeline(&act, false, 0u, 0u, 0u, 0u, &bb_down_mask, &bb_events, true);
		} else if (op < 92u) {
			/* Synth timer step (current or stale generation) */
			uint32_t g = ((fuzz_rng(&rng) % 4u) == 0u) ? (tracked_sgen ^ 0x33u) : tracked_sgen;
			rw_eb_step_synth_tick(&m, g, t_mach, &act);
			fuzz_replay_kernel_pipeline(&act, false, 0u, 0u, 0u, 0u, &bb_down_mask, &bb_events, true);
		} else if (op < 96u) {
			struct rw_edgeback_context ctx;
			ctx.version = RW_EB_ABI_VERSION;
			ctx.orientation = 1u + (fuzz_rng(&rng) % 4u);
			ctx.flags = (fuzz_rng(&rng) % 8u == 0u) ? (fuzz_rng(&rng) & 0x3Fu) : 0u;
			ctx.reserved = 0u;
			rw_eb_set_context(&m, &ctx, t_mach, t_us, &act);
			fuzz_replay_kernel_pipeline(&act, false, 0u, 0u, 0u, 0u, &bb_down_mask, &bb_events, true);
		} else if (op < 99u) {
			struct rw_edgeback_config cfg = rw_eb_config_default();
			cfg.enabled = ((fuzz_rng(&rng) % 7u) != 0u) ? 1u : 0u;
			cfg.edge_mask = fuzz_rng(&rng) & RW_EB_EDGE_BOTH;
			cfg.landscape_mode = fuzz_rng(&rng) % 3u;
			cfg.haptic_strength = fuzz_rng(&rng) % 4u;
			rw_eb_set_config(&m, &cfg, t_mach, t_us, &act);
			fuzz_replay_kernel_pipeline(&act, false, 0u, 0u, 0u, 0u, &bb_down_mask, &bb_events, true);
		} else {
			if ((fuzz_rng(&rng) & 1u) == 0u) {
				rw_eb_set_ui_attached(&m, (fuzz_rng(&rng) % 5u) != 0u, t_us, &act);
			} else {
				struct rw_edgeback_synth_req req = { 0u, 380u };
				rw_eb_request_test_synth(&m, &req, t_mach, &act);
			}
			fuzz_replay_kernel_pipeline(&act, false, 0u, 0u, 0u, 0u, &bb_down_mask, &bb_events, true);
		}

		if (act.arm_pending_timer) tracked_pgen = act.pending_timer_gen;
		if (act.arm_synth_timer) tracked_sgen = act.synth_timer_gen;

		/* Core fuzz invariants checked on every single step */
		if (m.hw_down_mask == 0u) {
			assert(m.state == RW_EB_STATE_IDLE);
			assert(m.pending_len == 0u);
			if (!m.synth_active) {
				assert(bb_down_mask == 0u);
			}
		}
	}

	/* Drain any remaining active fingers & synth -> must reach completely quiescent zero state */
	for (uint32_t f = 0u; f < RW_EB_MAX_HW_FINGERS; f++) {
		if (hw[f].down) {
			t_us += 2000ULL;
			rw_eb_step_touch(&m, REDWOOD_TOUCH_UP, f, hw[f].x, hw[f].y, ++t_mach, t_us, true, &act);
			fuzz_replay_kernel_pipeline(&act, true, REDWOOD_TOUCH_UP, f, hw[f].x, hw[f].y,
			    &bb_down_mask, &bb_events, true);
			hw[f].down = false;
		}
	}
	for (uint32_t k = 0u; k <= RW_EB_SYNTH_STEPS + 2u && m.synth_active; k++) {
		rw_eb_step_synth_tick(&m, 0u, ++t_mach, &act);
		fuzz_replay_kernel_pipeline(&act, false, 0u, 0u, 0u, 0u, &bb_down_mask, &bb_events, true);
	}
	assert(m.hw_down_mask == 0u && !m.synth_active);
	assert(m.state == RW_EB_STATE_IDLE && m.pending_len == 0u && bb_down_mask == 0u);
	assert(bb_events > 10000ULL);

	/* Pass 2: 10,000 steps of malformed/corrupted packets (duplicate DOWN, stray MOVE/UP, bad coords) */
	step_attached_machine(&m);
	for (uint32_t step = 0u; step < 10000u; step++) {
		uint32_t type = 1u + (fuzz_rng(&rng) % 6u);
		uint32_t f = fuzz_rng(&rng) % 16u;
		uint32_t x = fuzz_rng(&rng) % 90000u;
		uint32_t y = fuzz_rng(&rng) % 90000u;
		uint64_t ts = (fuzz_rng(&rng) & 1u) ? t_us : (t_us - (fuzz_rng(&rng) % 50000u));
		t_us += 2000ULL;
		rw_eb_step_touch(&m, type, f, x, y, ++t_mach, ts, (fuzz_rng(&rng) & 3u) != 0u, &act);
		assert(act.flush_count <= (RW_EB_PENDING_BUF_CAP + 2u));
		assert(act.ui_evt_count <= 2u);
	}
	for (uint32_t f = 0u; f < RW_EB_MAX_HW_FINGERS; f++) {
		if ((m.hw_down_mask & (1u << f)) != 0u) {
			rw_eb_step_touch(&m, REDWOOD_TOUCH_UP, f, 0u, 0u, ++t_mach, t_us + 5000ULL, true, &act);
		}
	}
	assert(m.hw_down_mask == 0u && m.state == RW_EB_STATE_IDLE && m.pending_len == 0u);
}

static void
test_root_fallback_decision(void)
{
	struct rw_eb_app_snapshot b, a;

	/* Null guards must fail-safe (HANDLED, never GO_HOME) */
	memset(&b, 0, sizeof(b));
	assert(rw_eb_decide_root_action(NULL, &b) == RW_EB_APP_ACT_HANDLED);
	assert(rw_eb_decide_root_action(&b, NULL) == RW_EB_APP_ACT_HANDLED);

	/* 1. Step A: real navigation / VC lifecycle / modal_depth / transition / URL changes -> HANDLED */
	memset(&b, 0, sizeof(b));
	b.top_vc_id = 0x1000u;
	b.nav_depth_sum = 2u;
	b.modal_depth = 2u;
	b.web_url_hash = 0xdeadbeefULL;
	b.hscroll_sum_pt = 100.0;
	b.has_poppable_nav = 1u;

	a = b;
	a.nav_event_seq++;
	assert(rw_eb_decide_root_action(&b, &a) == RW_EB_APP_ACT_HANDLED);

	a = b;
	a.appear_seq++;
	assert(rw_eb_decide_root_action(&b, &a) == RW_EB_APP_ACT_HANDLED);

	a = b;
	a.disappear_seq++;
	assert(rw_eb_decide_root_action(&b, &a) == RW_EB_APP_ACT_HANDLED);

	a = b;
	a.top_vc_id = 0x2000u;
	assert(rw_eb_decide_root_action(&b, &a) == RW_EB_APP_ACT_HANDLED);

	a = b;
	a.nav_depth_sum = 1u;
	assert(rw_eb_decide_root_action(&b, &a) == RW_EB_APP_ACT_HANDLED);

	/* Nested modal transition (modal_depth 2 -> 1 and 1 -> 2) -> HANDLED */
	a = b;
	a.modal_depth = 1u;
	assert(rw_eb_decide_root_action(&b, &a) == RW_EB_APP_ACT_HANDLED);

	a = b;
	a.modal_depth = 3u;
	assert(rw_eb_decide_root_action(&b, &a) == RW_EB_APP_ACT_HANDLED);

	a = b;
	a.in_transition = 1u;
	assert(rw_eb_decide_root_action(&b, &a) == RW_EB_APP_ACT_HANDLED);

	a = b;
	a.web_url_hash = 0xcafebabeULL;
	assert(rw_eb_decide_root_action(&b, &a) == RW_EB_APP_ACT_HANDLED);

	/* 2. App Store screenshot preview modal: horizontal scroll / pan jitter must NOT block DISMISS_MODAL */
	memset(&b, 0, sizeof(b));
	b.top_vc_id = 0x2500u;
	b.has_modal = 1u;
	b.modal_locked = 0u;
	b.modal_depth = 1u;
	b.has_poppable_nav = 0u;
	b.hscroll_sum_pt = 100.0;
	a = b;
	a.hscroll_sum_pt = 480.0; /* +380pt gallery swipe */
	a.custom_pan_seq++;
	assert(rw_eb_decide_root_action(&b, &a) == RW_EB_APP_ACT_DISMISS_MODAL);

	a = b;
	a.hscroll_sum_pt = 55.0; /* -45pt gallery swipe */
	a.custom_pan_seq++;
	assert(rw_eb_decide_root_action(&b, &a) == RW_EB_APP_ACT_DISMISS_MODAL);

	/* 3. Modal with pushed UINavigationController: POP_NAV first, then DISMISS_MODAL after pop */
	memset(&b, 0, sizeof(b));
	b.top_vc_id = 0x2600u;
	b.has_modal = 1u;
	b.modal_depth = 1u;
	b.has_poppable_nav = 1u;
	b.nav_depth_sum = 2u;
	a = b;
	assert(rw_eb_decide_root_action(&b, &a) == RW_EB_APP_ACT_POP_NAV);

	b.has_poppable_nav = a.has_poppable_nav = 0u;
	b.nav_depth_sum = a.nav_depth_sum = 1u;
	assert(rw_eb_decide_root_action(&b, &a) == RW_EB_APP_ACT_DISMISS_MODAL);

	/* 4. Step B priority cascade when app did not handle the gesture */
	memset(&b, 0, sizeof(b));
	b.top_vc_id = 0x4000u;
	b.has_active_search = 1u;
	b.has_modal = 1u;
	b.modal_depth = 1u;
	b.has_poppable_nav = 1u;
	b.split_on_secondary = 1u;
	b.web_can_go_back = 1u;
	b.has_engine_vc = 1u;
	a = b;
	assert(rw_eb_decide_root_action(&b, &a) == RW_EB_APP_ACT_DEACTIVATE_SEARCH);

	b.has_active_search = a.has_active_search = 0u;
	assert(rw_eb_decide_root_action(&b, &a) == RW_EB_APP_ACT_POP_NAV);

	b.has_poppable_nav = a.has_poppable_nav = 0u;
	a.modal_locked = 1u;
	assert(rw_eb_decide_root_action(&b, &a) == RW_EB_APP_ACT_HANDLED);

	a.modal_locked = 0u;
	assert(rw_eb_decide_root_action(&b, &a) == RW_EB_APP_ACT_DISMISS_MODAL);

	b.has_modal = a.has_modal = 0u;
	b.modal_depth = a.modal_depth = 0u;
	assert(rw_eb_decide_root_action(&b, &a) == RW_EB_APP_ACT_POP_SPLIT_PRIMARY);

	b.split_on_secondary = a.split_on_secondary = 0u;
	assert(rw_eb_decide_root_action(&b, &a) == RW_EB_APP_ACT_WEB_GOBACK);

	b.web_can_go_back = a.web_can_go_back = 0u;
	assert(rw_eb_decide_root_action(&b, &a) == RW_EB_APP_ACT_SKIP_ENGINE);

	/* 5. Step C at App root: custom drawer pan -> HANDLED; horizontal scroll only -> GO_HOME */
	b.has_engine_vc = a.has_engine_vc = 0u;
	assert(rw_eb_decide_root_action(&b, &a) == RW_EB_APP_ACT_GO_HOME);

	a = b;
	a.hscroll_sum_pt = 380.0; /* Root horizontal carousel scroll only -> GO_HOME */
	assert(rw_eb_decide_root_action(&b, &a) == RW_EB_APP_ACT_GO_HOME);

	a = b;
	a.hscroll_sum_pt = -45.0;
	assert(rw_eb_decide_root_action(&b, &a) == RW_EB_APP_ACT_GO_HOME);

	a = b;
	a.custom_pan_seq++; /* Root custom non-scroll drawer pan -> HANDLED */
	assert(rw_eb_decide_root_action(&b, &a) == RW_EB_APP_ACT_HANDLED);
}

static void
test_gesture_state_packing_and_claim(void)
{
	uint32_t gid = 999u;

	/* Cancelled / invalid packs must yield 0ULL and never claim */
	assert(rw_eb_pack_gesture_state(false, false, 1u, 100u) == 0ULL);
	assert(rw_eb_pack_gesture_state(true, false, 0u, 100u) == 0ULL);
	assert(rw_eb_pack_gesture_state(false, true, 0u, 100u) == 0ULL);
	assert(!rw_eb_should_claim_synth_touch(0ULL, 100u, 0u, 2.0, &gid));
	assert(gid == 999u);
	/* Missing both ACTIVE and COMMIT bits must fail even if gid != 0 */
	assert(!rw_eb_should_claim_synth_touch(((uint64_t)7u << 32) | 100u, 100u, 0u, 2.0, &gid));

	/* Active hold (<= 10000ms) */
	uint64_t gs_hold = rw_eb_pack_gesture_state(true, false, 42u, 1000u);
	assert((gs_hold & RW_EB_GSTATE_ACTIVE_BIT) != 0ULL);
	assert((gs_hold & RW_EB_GSTATE_COMMIT_BIT) == 0ULL);
	assert(rw_eb_should_claim_synth_touch(gs_hold, 1000u, 0u, -4.0, &gid) && gid == 42u);
	gid = 0u;
	assert(rw_eb_should_claim_synth_touch(gs_hold, 11000u, 0u, 14.0, &gid) && gid == 42u);
	assert(rw_eb_should_claim_synth_touch(gs_hold, 11000u, 0u, 1.0, NULL));
	gid = 77u;
	assert(!rw_eb_should_claim_synth_touch(gs_hold, 11001u, 0u, 1.0, &gid));
	assert(!rw_eb_should_claim_synth_touch(gs_hold, 1500u, 42u, 1.0, &gid));
	assert(!rw_eb_should_claim_synth_touch(gs_hold, 1500u, 0u, -4.01, &gid));
	assert(!rw_eb_should_claim_synth_touch(gs_hold, 1500u, 0u, 14.01, &gid));
	assert(!rw_eb_should_claim_synth_touch(gs_hold, 1500u, 0u, NAN, &gid));
	assert(gid == 77u);

	/* Committed (<= 450ms) and max 30-bit gid 0x3FFFFFFF */
	uint64_t gs_commit = rw_eb_pack_gesture_state(false, true, 0x3FFFFFFFu, 5000u);
	assert((gs_commit & RW_EB_GSTATE_COMMIT_BIT) != 0ULL);
	assert((gs_commit & RW_EB_GSTATE_ACTIVE_BIT) == 0ULL);
	assert(rw_eb_should_claim_synth_touch(gs_commit, 5000u, 0u, 1.0, &gid) && gid == 0x3FFFFFFFu);
	gid = 0u;
	assert(rw_eb_should_claim_synth_touch(gs_commit, 5450u, 0u, 1.0, &gid) && gid == 0x3FFFFFFFu);
	assert(!rw_eb_should_claim_synth_touch(gs_commit, 5451u, 0u, 1.0, &gid));

	/* 32-bit modular clock wraparound across UINT32_MAX */
	uint32_t t_near_wrap = 0xFFFFFF9Cu; /* UINT32_MAX - 99 */
	uint64_t gs_wrap_commit = rw_eb_pack_gesture_state(false, true, 99u, t_near_wrap);
	assert(rw_eb_should_claim_synth_touch(gs_wrap_commit, 50u, 0u, 3.0, &gid) && gid == 99u); /* dt=150ms */
	gid = 0u;
	assert(rw_eb_should_claim_synth_touch(gs_wrap_commit, 350u, 0u, 3.0, &gid) && gid == 99u); /* dt=450ms */
	assert(!rw_eb_should_claim_synth_touch(gs_wrap_commit, 351u, 0u, 3.0, &gid)); /* dt=451ms */

	uint64_t gs_wrap_hold = rw_eb_pack_gesture_state(true, false, 100u, t_near_wrap);
	assert(rw_eb_should_claim_synth_touch(gs_wrap_hold, 351u, 0u, 3.0, &gid) && gid == 100u); /* dt=451ms */
	gid = 0u;
	assert(rw_eb_should_claim_synth_touch(gs_wrap_hold, 9900u, 0u, 3.0, &gid) && gid == 100u); /* dt=10000ms */
	assert(!rw_eb_should_claim_synth_touch(gs_wrap_hold, 9901u, 0u, 3.0, &gid)); /* dt=10001ms */
}

static void
test_wkwebview_init_guard(void)
{
	int dummy = 42;
	assert(rw_eb_wkwebview_should_skip_geometry_update(0x1a0, NULL) == true);
	assert(rw_eb_wkwebview_should_skip_geometry_update(0, NULL) == true);
	assert(rw_eb_wkwebview_should_skip_geometry_update(0x1a0, &dummy) == false);
	assert(rw_eb_wkwebview_should_skip_geometry_update(0, &dummy) == false);
	assert(rw_eb_wkwebview_should_skip_geometry_update(-1, NULL) == false);
	assert(rw_eb_wkwebview_should_skip_geometry_update(-1, &dummy) == false);
}

static void
test_synth_touch_click_isolation(void)
{
	int out = -1;

	/* Responder touch drop: only when synth is active and event has solely that touch */
	assert(rw_eb_should_drop_responder_touches(true, 1u, true) == true);
	assert(rw_eb_should_drop_responder_touches(false, 1u, true) == false);
	assert(rw_eb_should_drop_responder_touches(true, 0u, false) == false);
	assert(rw_eb_should_drop_responder_touches(true, 2u, true) == false);
	assert(rw_eb_should_drop_responder_touches(true, 1u, false) == false);

	/* Window sendEvent drop: only at app root with solely the active synth touch */
	assert(rw_eb_should_drop_window_event(true, true, 1u, true) == true);
	assert(rw_eb_should_drop_window_event(false, true, 1u, true) == false);
	assert(rw_eb_should_drop_window_event(true, false, 1u, true) == false);
	assert(rw_eb_should_drop_window_event(true, true, 0u, false) == false);
	assert(rw_eb_should_drop_window_event(true, true, 2u, true) == false);
	assert(rw_eb_should_drop_window_event(true, true, 1u, false) == false);

	/* rw_eb_snapshot_is_at_root: NULL -> false, clean root -> true, each non-root flag -> false */
	struct rw_eb_app_snapshot snap;
	memset(&snap, 0, sizeof(snap));
	assert(rw_eb_snapshot_is_at_root(NULL) == false);
	assert(rw_eb_snapshot_is_at_root(&snap) == true);
	snap.in_transition = 1u; assert(rw_eb_snapshot_is_at_root(&snap) == false); snap.in_transition = 0u;
	snap.has_active_search = 1u; assert(rw_eb_snapshot_is_at_root(&snap) == false); snap.has_active_search = 0u;
	snap.has_poppable_nav = 1u; assert(rw_eb_snapshot_is_at_root(&snap) == false); snap.has_poppable_nav = 0u;
	snap.has_modal = 1u; assert(rw_eb_snapshot_is_at_root(&snap) == false); snap.has_modal = 0u;
	snap.split_on_secondary = 1u; assert(rw_eb_snapshot_is_at_root(&snap) == false); snap.split_on_secondary = 0u;
	snap.web_can_go_back = 1u; assert(rw_eb_snapshot_is_at_root(&snap) == false); snap.web_can_go_back = 0u;
	snap.has_engine_vc = 1u; assert(rw_eb_snapshot_is_at_root(&snap) == false); snap.has_engine_vc = 0u;

	/* At app root (started_at_root=true): ALL recognizers including edge-pan & custom pan muted on 1..3 */
	for (int ns = 1; ns <= 3; ns++) {
		out = -1;
		assert(rw_eb_should_suppress_gr_state(true, true, false, false, false, 0, ns, &out) == true && out == 5);
		out = -1;
		assert(rw_eb_should_suppress_gr_state(true, false, false, false, false, 0, ns, &out) == true && out == 5);
		out = -1;
		assert(rw_eb_should_suppress_gr_state(true, false, false, false, false, 1, ns, &out) == true && out == 4);
		out = -1;
		assert(rw_eb_should_suppress_gr_state(true, false, false, false, false, 2, ns, &out) == true && out == 4);
	}
	assert(rw_eb_should_suppress_gr_state(true, true, true, true, true, 0, 0, &out) == false);
	assert(rw_eb_should_suppress_gr_state(true, true, true, true, true, 1, 4, &out) == false);
	assert(rw_eb_should_suppress_gr_state(true, true, true, true, true, 0, 5, &out) == false);
	assert(rw_eb_should_suppress_gr_state(true, false, false, false, false, 0, 3, NULL) == true);

	/* On sub-pages (started_at_root=false): UIScreenEdgePanGestureRecognizer MUST never be suppressed */
	for (int ns = 0; ns <= 5; ns++) {
		out = 99;
		assert(rw_eb_should_suppress_gr_state(false, true, true, true, true, 0, ns, &out) == false);
		assert(out == 99);
	}

	/* Tap / LongPress suppressed on Began(1), Changed(2), Ended(3); Cancelled if active else Failed */
	for (int ns = 1; ns <= 3; ns++) {
		out = -1;
		assert(rw_eb_should_suppress_gr_state(false, false, true, false, false, 0, ns, &out) == true && out == 5);
		out = -1;
		assert(rw_eb_should_suppress_gr_state(false, false, true, false, false, 1, ns, &out) == true && out == 4);
		out = -1;
		assert(rw_eb_should_suppress_gr_state(false, false, true, false, false, 2, ns, &out) == true && out == 4);
	}
	assert(rw_eb_should_suppress_gr_state(false, false, true, false, false, 0, 0, &out) == false);
	assert(rw_eb_should_suppress_gr_state(false, false, true, false, false, 1, 4, &out) == false);
	assert(rw_eb_should_suppress_gr_state(false, false, true, false, false, 0, 5, &out) == false);
	assert(rw_eb_should_suppress_gr_state(false, false, true, false, false, 0, 3, NULL) == true);

	/* Scroll pan suppressed on Began(1)/Changed(2) only, not Ended(3)/Cancelled(4)/Failed(5) */
	assert(rw_eb_should_suppress_gr_state(false, false, false, true, false, 0, 1, &out) == true && out == 5);
	assert(rw_eb_should_suppress_gr_state(false, false, false, true, false, 2, 2, &out) == true && out == 4);
	assert(rw_eb_should_suppress_gr_state(false, false, false, true, false, 1, 3, &out) == false);
	assert(rw_eb_should_suppress_gr_state(false, false, false, true, false, 1, 4, &out) == false);
	assert(rw_eb_should_suppress_gr_state(false, false, false, true, false, 0, 5, &out) == false);

	/* Scroll swipe suppressed on Began(1), Changed(2), Ended(3) */
	for (int ns = 1; ns <= 3; ns++) {
		assert(rw_eb_should_suppress_gr_state(false, false, false, false, true, 0, ns, &out) == true && out == 5);
	}

	/* Custom non-scroll pan on sub-pages (all false) MUST never be suppressed */
	for (int ns = 0; ns <= 5; ns++) {
		assert(rw_eb_should_suppress_gr_state(false, false, false, false, false, 0, ns, &out) == false);
	}

	/* Commit-sequence fallback claim guard */
	uint64_t t0 = 1000000000ULL;
	assert(rw_eb_should_claim_synth_touch_by_commit(1u, 0u, t0, t0, -4.0) == true);
	assert(rw_eb_should_claim_synth_touch_by_commit(1u, 0u, t0 + 200000000ULL, t0, 14.0) == true);
	assert(rw_eb_should_claim_synth_touch_by_commit(0u, 0u, t0, t0, 1.0) == false);
	assert(rw_eb_should_claim_synth_touch_by_commit(1u, 1u, t0, t0, 1.0) == false);
	assert(rw_eb_should_claim_synth_touch_by_commit(2u, 1u, t0 + 200000001ULL, t0, 1.0) == false);
	assert(rw_eb_should_claim_synth_touch_by_commit(2u, 1u, t0 - 1ULL, t0, 1.0) == false);
	assert(rw_eb_should_claim_synth_touch_by_commit(2u, 1u, t0, t0, -4.01) == false);
	assert(rw_eb_should_claim_synth_touch_by_commit(2u, 1u, t0, t0, 14.01) == false);
	assert(rw_eb_should_claim_synth_touch_by_commit(2u, 1u, t0, t0, NAN) == false);
}

int
main(void)
{
	test_abi_and_sanitize();
	test_orientations_and_edgefix_parity();
	test_fail_open_and_context_gating();
	test_default_right_edge_preserves_native_left();
	test_right_and_left_commit_and_synth_playback();
	test_flushes_and_rejections();
	test_hysteresis_flick_and_cooldown();
	test_multitouch_and_synth_collision();
	test_landscape_double_swipe();
	test_ui_math_and_blacklist();
	test_single_frame_pending_to_armed_leap();
	test_480hz_high_rate_pending_and_velocity();
	test_stale_timer_generation_races();
	test_panel_off_mid_gesture_and_duplicate_down();
	test_config_change_and_exclusions();
	test_fuzz_100k_touch_pairing_invariant();
	test_root_fallback_decision();
	test_gesture_state_packing_and_claim();
	test_wkwebview_init_guard();
	test_synth_touch_click_isolation();
	printf("ALL_EDGEBACK_HOST_TESTS_PASSED\n");
	return 0;
}
"""


def main() -> int:
    print("=== Host Suite: Android-Style Edge-Back Gesture ===")
    test_static_invariants()
    compilers = find_compilers()
    with tempfile.TemporaryDirectory(prefix="nx789j_edgeback_") as td:
        tmp = Path(td)
        cpath = tmp / "test_edgeback.c"
        cpath.write_text(TEST_C, encoding="utf-8")
        env = dict(os.environ)
        env["ASAN_OPTIONS"] = (
            "detect_leaks=0:halt_on_error=1:abort_on_error=1"
            if sys.platform == "darwin"
            else "detect_leaks=1:halt_on_error=1:abort_on_error=1"
        )
        env["UBSAN_OPTIONS"] = "print_stacktrace=1:halt_on_error=1"
        sanitized = 0
        for label, cc in compilers:
            use_san = compiler_supports_asan_ubsan(cc, tmp)
            opt = "-O1" if use_san else "-O2"
            san = (
                ["-fsanitize=address,undefined", "-fno-sanitize-recover=undefined", "-fno-omit-frame-pointer"]
                if use_san else []
            )
            bin_p = tmp / f"test_{label}"
            subprocess.run(
                [
                    cc, "-std=c11", opt, "-g", "-Wall", "-Wextra", "-Werror",
                    *san, f"-I{BSD_DIR}", f"-I{EB_DIR}",
                    str(cpath), "-lm", "-o", str(bin_p),
                ],
                check=True,
            )
            res = subprocess.run([str(bin_p)], env=env, capture_output=True, text=True, check=False)
            if res.returncode != 0 or "ALL_EDGEBACK_HOST_TESTS_PASSED" not in res.stdout:
                raise SystemExit(f"Host test failed ({label}): rc={res.returncode}\n{res.stdout}\n{res.stderr}")
            if use_san:
                sanitized += 1
                print(f"  [2/2] ASan+LSan+UBSan -Wall -Wextra -Werror ({label}: {cc}) PASS")
            else:
                print(f"  [2/2] Strict -O2 -Wall -Wextra -Werror ({label}: {cc}) PASS")
        assert sanitized >= 1, "Expected at least one compiler with ASan+UBSan support!"
    print("ALL_EDGEBACK_HOST_TESTS_OK")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
