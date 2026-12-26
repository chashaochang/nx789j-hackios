#!/usr/bin/env python3
"""
Dual-compiler (clang + gcc) strict ASan+LSan+UBSan (-Wall -Wextra -Werror)
host verification suite for NX789J Display Align & MobileGestalt CacheData patcher.
"""
from __future__ import annotations

import os
from pathlib import Path
import plistlib
import re
import shutil
import struct
import subprocess
import tempfile

WT = Path(__file__).resolve().parents[2]
DA_DIR = WT / "userland/display_align"
BUILD_SCRIPT = WT / "scripts/userland/build_display_align_loh.py"
WORK_ROOT = WT.parent / "hakios-work"
MG_C = WORK_ROOT / "mg-screenclass-fix/rw_patch_mg_screenclass.c"
DEPLOY_WIN = WORK_ROOT / "display-align-build/deploy_display_align_win.py"

STATIC_FILES = [
    DA_DIR / "rw_display_align_core.h",
    DA_DIR / "RedwoodDisplayAlign.m",
    BUILD_SCRIPT,
    MG_C,
    DEPLOY_WIN,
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

    m_nc = strip_c_comments((DA_DIR / "RedwoodDisplayAlign.m").read_text(encoding="utf-8"))
    h_nc = strip_c_comments((DA_DIR / "rw_display_align_core.h").read_text(encoding="utf-8"))
    mg_nc = strip_c_comments(MG_C.read_text(encoding="utf-8"))

    for label, src in (("RedwoodDisplayAlign.m", m_nc), ("rw_display_align_core.h", h_nc), ("rw_patch_mg_screenclass.c", mg_nc)):
        assert "PrivateFrameworks" not in src, f"PrivateFrameworks found in {label}"
    for forbidden in ("NSTimer", "dispatch_source_set_timer"):
        assert forbidden not in m_nc, f"Forbidden timer API {forbidden} in RedwoodDisplayAlign.m"
    assert "t_in_system_aperture" in m_nc, "Expected t_in_system_aperture guard in RedwoodDisplayAlign.m"
    assert "rw_da_should_skip_view_corner_clamp" in m_nc, "Expected rw_da_should_skip_view_corner_clamp in RedwoodDisplayAlign.m"
    assert "g_cr_is_icon_zoom" in m_nc, "Expected g_cr_is_icon_zoom in RedwoodDisplayAlign.m"
    assert "RW_DA_MAX_DISPLAY_CORNER_RADIUS" in h_nc, "Expected RW_DA_MAX_DISPLAY_CORNER_RADIUS in rw_display_align_core.h"
    assert "/var/jb/.display_align_disabled" in m_nc, "Missing kill-switch 1 in RedwoodDisplayAlign.m"
    assert "/var/jb/.tweaks_disabled" in m_nc, "Missing kill-switch 2 in RedwoodDisplayAlign.m"
    assert "/private/var/hakios/display_align.conf" in m_nc, "Missing display_align.conf path in RedwoodDisplayAlign.m"
    assert "RW_DISPLAY_CORNER_RADIUS" in m_nc, "Missing RW_DISPLAY_CORNER_RADIUS env override"
    print("  [1/3] Static LF=0, 0 PrivateFrameworks, 0 forbidden timers, kill-switches PASS")


TEST_C = r"""
#include <assert.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "rw_display_align_core.h"

static void
build_canon_cachedata(uint8_t *buf, size_t len, int32_t slot1_val, int32_t slot2_val)
{
	static const uint8_t one_q[8] = { 1u, 0u, 0u, 0u, 0u, 0u, 0u, 0u };
	memset(buf, 0, len);

	/* 62.0f at 0x0368 */
	buf[0x036a] = 0x78u;
	buf[0x036b] = 0x42u;
	/* dpi 495 at 0x0e48 and scale 3.0f at 0x0e50 */
	rw_da_write_u32_le(buf + 0x0e48u, 495u);
	rw_da_write_u32_le(buf + 0x0e50u, 0x40400000u);

	/* Slot 1 neighborhood around 0x0470 */
	memcpy(buf + 0x0438u, one_q, 8u);
	rw_da_write_u32_le(buf + 0x0470u, (uint32_t)slot1_val);
	for (size_t k = 0u; k < 3u; k++) {
		memcpy(buf + 0x04a0u + k * 8u, one_q, 8u);
	}

	/* Slot 2 neighborhood around 0x15e0 + bool bitmap at 0x15e8 */
	for (size_t k = 0u; k < 3u; k++) {
		memcpy(buf + 0x15c0u + k * 8u, one_q, 8u);
	}
	rw_da_write_u32_le(buf + 0x15e0u, (uint32_t)slot2_val);
	for (size_t i = 0u; i < 8u; i++) {
		buf[0x15e8u + i] = 1u;
	}
	buf[0x15f0u] = 1u;
	buf[0x15f3u] = 1u;
	buf[0x15f5u] = 1u;
	buf[0x15f6u] = 1u;
}

static void
test_corner_clamping(void)
{
	double tl, bl, br, tr;
	bool changed;

	/* Standard full-screen 62.0 -> 6.0 */
	tl = 62.0; bl = 62.0; br = 62.0; tr = 62.0;
	changed = rw_da_clamp_radii(&tl, &bl, &br, &tr, 6.0, 20.0);
	assert(changed);
	assert(tl == 6.0 && bl == 6.0 && br == 6.0 && tr == 6.0);

	/* Exact threshold 20.0 -> 6.0, below threshold preserved */
	tl = 20.0; bl = 19.99; br = 0.0; tr = 39.0;
	changed = rw_da_clamp_radii(&tl, &bl, &br, &tr, 6.0, 20.0);
	assert(changed);
	assert(tl == 6.0 && fabs(bl - 19.99) < 1e-9 && br == 0.0 && tr == 6.0);

	/* All small / zero radii preserved (returns false) */
	tl = 0.0; bl = 8.0; br = 12.0; tr = 16.0;
	changed = rw_da_clamp_radii(&tl, &bl, &br, &tr, 6.0, 20.0);
	assert(!changed);
	assert(tl == 0.0 && bl == 8.0 && br == 12.0 && tr == 16.0);

	/* NaN / Inf / negative / NULL pointers handled safely */
	tl = NAN; bl = INFINITY; br = -5.0; tr = 47.33;
	changed = rw_da_clamp_radii(&tl, &bl, &br, &tr, 6.0, 20.0);
	assert(changed);
	assert(isnan(tl) && isinf(bl) && br == -5.0 && tr == 6.0);
	assert(!rw_da_clamp_radii(NULL, NULL, NULL, NULL, 6.0, 20.0));

	/* Target >= r does not inflate */
	tl = 22.0; bl = 55.0; br = 10.0; tr = 25.0;
	changed = rw_da_clamp_radii(&tl, &bl, &br, &tr, 25.0, 20.0);
	assert(changed);
	assert(tl == 22.0 && bl == 25.0 && br == 10.0 && tr == 25.0);

	/* Inverse-scaled icon-zoom radii (> RW_DA_MAX_DISPLAY_CORNER_RADIUS=64.0) left untouched */
	assert(fabs(rw_da_clamp_radius(105.4, 6.0, 20.0) - 105.4) < 1e-9);
	assert(fabs(rw_da_clamp_radius(202.7, 6.0, 20.0) - 202.7) < 1e-9);
	assert(fabs(rw_da_clamp_radius(64.01, 6.0, 20.0) - 64.01) < 1e-9);
	assert(rw_da_clamp_radius(64.0, 6.0, 20.0) == 6.0);
	assert(rw_da_clamp_radius(55.0, 6.0, 20.0) == 6.0);
	assert(fabs(rw_da_clamp_radius(14.5, 6.0, 20.0) - 14.5) < 1e-9);

	tl = 105.4; bl = 202.7; br = 105.4; tr = 202.7;
	changed = rw_da_clamp_radii(&tl, &bl, &br, &tr, 6.0, 20.0);
	assert(!changed);
	assert(fabs(tl - 105.4) < 1e-9 && fabs(bl - 202.7) < 1e-9);

	/* rw_da_any_radius_exceeds checks finite corners strictly > limit */
	assert(!rw_da_any_radius_exceeds(62.0, 62.0, 62.0, 62.0, RW_DA_MAX_DISPLAY_CORNER_RADIUS));
	assert(!rw_da_any_radius_exceeds(64.0, 64.0, 64.0, 64.0, RW_DA_MAX_DISPLAY_CORNER_RADIUS));
	assert(rw_da_any_radius_exceeds(64.0, 105.4, 64.0, 64.0, RW_DA_MAX_DISPLAY_CORNER_RADIUS));
	assert(rw_da_any_radius_exceeds(202.7, 0.0, 0.0, 0.0, RW_DA_MAX_DISPLAY_CORNER_RADIUS));
	assert(!rw_da_any_radius_exceeds(NAN, INFINITY, -10.0, 62.0, RW_DA_MAX_DISPLAY_CORNER_RADIUS));
	assert(rw_da_any_radius_exceeds(NAN, 105.4, 0.0, 0.0, RW_DA_MAX_DISPLAY_CORNER_RADIUS));
	assert(!rw_da_any_radius_exceeds(105.4, 105.4, 105.4, 105.4, NAN));

	/* rw_da_is_icon_zoom_modifier_class matches all 13 zoom/transition patterns and rejects non-zoom */
	assert(rw_da_is_icon_zoom_modifier_class("SBFullScreenToHomeIconZoomSwitcherModifier"));
	assert(rw_da_is_icon_zoom_modifier_class("SBHomeScreenZoomDownSwitcherModifier"));
	assert(rw_da_is_icon_zoom_modifier_class("SBZoomUpSwitcherModifier"));
	assert(rw_da_is_icon_zoom_modifier_class("SBFullScreenToHomeSwitcherModifier"));
	assert(rw_da_is_icon_zoom_modifier_class("SBFromHomeSwitcherModifier"));
	assert(rw_da_is_icon_zoom_modifier_class("SBCenterZoomSwitcherModifier"));
	assert(rw_da_is_icon_zoom_modifier_class("SBCrossblurSwitcherModifier"));
	assert(rw_da_is_icon_zoom_modifier_class("SBDosidoSwitcherModifier"));
	assert(rw_da_is_icon_zoom_modifier_class("SBPulseSwitcherModifier"));
	assert(rw_da_is_icon_zoom_modifier_class("SBPortalSwitcherModifier"));
	assert(rw_da_is_icon_zoom_modifier_class("SBFolderSwitcherModifier"));
	assert(rw_da_is_icon_zoom_modifier_class("SBSpotlightSwitcherModifier"));
	assert(rw_da_is_icon_zoom_modifier_class("SBWidgetSwitcherModifier"));
	assert(!rw_da_is_icon_zoom_modifier_class(NULL));
	assert(!rw_da_is_icon_zoom_modifier_class(""));
	assert(!rw_da_is_icon_zoom_modifier_class("SBDeckSwitcherModifier"));
	assert(!rw_da_is_icon_zoom_modifier_class("SBGridSwitcherModifier"));
	assert(!rw_da_is_icon_zoom_modifier_class("SBFluidSwitcherRootSwitcherModifier"));
	assert(!rw_da_is_icon_zoom_modifier_class("SBFullScreenAppLayoutSwitcherModifier"));
	assert(!rw_da_is_icon_zoom_modifier_class("SBHomeGestureSwitcherModifier"));
	assert(!rw_da_is_icon_zoom_modifier_class("SBHomeToGridSwitcherModifier"));

	/* Target = 14.0 default (threshold remains 20.0) */
	assert(RW_DA_DEFAULT_CORNER_RADIUS == 14.0);
	assert(RW_DA_DEFAULT_THRESHOLD == 20.0);
	tl = 62.0; bl = 39.0; br = 20.0; tr = 16.0;
	changed = rw_da_clamp_radii(&tl, &bl, &br, &tr, 14.0, 20.0);
	assert(changed);
	assert(tl == 14.0 && bl == 14.0 && br == 14.0 && tr == 16.0);
	tl = 20.0; bl = 20.0; br = 16.0; tr = 105.4;
	changed = rw_da_clamp_radii(&tl, &bl, &br, &tr, 14.0, 20.0);
	assert(changed);
	assert(tl == 14.0 && bl == 14.0 && br == 16.0 && fabs(tr - 105.4) < 1e-9);

	/* Explicit target = 20.0 remains supported */
	tl = 20.0; bl = 20.0; br = 16.0; tr = 105.4;
	changed = rw_da_clamp_radii(&tl, &bl, &br, &tr, 20.0, 20.0);
	assert(!changed);
	assert(tl == 20.0 && bl == 20.0 && br == 16.0 && fabs(tr - 105.4) < 1e-9);

	/* Target = 24.0 does not inflate 20.0 */
	tl = 62.0; bl = 20.0; br = 10.0; tr = 32.0;
	changed = rw_da_clamp_radii(&tl, &bl, &br, &tr, 24.0, 20.0);
	assert(changed);
	assert(tl == 24.0 && bl == 20.0 && br == 10.0 && tr == 24.0);

	/* Env parsing */
	bool en = false;
	assert(rw_da_parse_corner_radius_env(NULL, &en) == RW_DA_DEFAULT_CORNER_RADIUS && en);
	assert(rw_da_parse_corner_radius_env("", &en) == RW_DA_DEFAULT_CORNER_RADIUS && en);
	assert(rw_da_parse_corner_radius_env("10.5", &en) == 10.5 && en);
	assert(rw_da_parse_corner_radius_env("0", &en) == 0.0 && en);
	assert(rw_da_parse_corner_radius_env("native", &en) == 62.0 && !en);
	assert(rw_da_parse_corner_radius_env("off", &en) == 62.0 && !en);
	assert(rw_da_parse_corner_radius_env("-1", &en) == 62.0 && !en);
	assert(rw_da_parse_corner_radius_env("bad", &en) == RW_DA_DEFAULT_CORNER_RADIUS && en);
	assert(rw_da_parse_corner_radius_env("999", &en) == RW_DA_DEFAULT_CORNER_RADIUS && en);
}

static void
test_config_file_parsing(void)
{
	double r = -1.0;
	bool en = false;

	/* Plain single-line numeric value */
	const char *c1 = "18.5\n";
	assert(rw_da_parse_corner_radius_conf_buf(c1, strlen(c1), &r, &en));
	assert(r == 18.5 && en);

	/* Key-value with comments and CRLF */
	const char *c2 = "# comment\ncorner_radius = 22.0 # inline\r\n";
	assert(rw_da_parse_corner_radius_conf_buf(c2, strlen(c2), &r, &en));
	assert(r == 22.0 && en);

	/* Env-name key */
	const char *c3 = "RW_DISPLAY_CORNER_RADIUS=16";
	assert(rw_da_parse_corner_radius_conf_buf(c3, strlen(c3), &r, &en));
	assert(r == 16.0 && en);

	/* Multiple lines: last valid entry wins; unknown keys and invalid lines ignored */
	const char *c4 =
		"corner_radius = 14\n"
		"other_key = 30\n"
		"corner_radius = bad\n"
		"corner_radius = 999\n"
		"corner_radius = 24.5\n"
		"unknown = 12\n";
	assert(rw_da_parse_corner_radius_conf_buf(c4, strlen(c4), &r, &en));
	assert(r == 24.5 && en);

	/* Disable tokens */
	const char *c5 = "corner_radius = native\n";
	assert(rw_da_parse_corner_radius_conf_buf(c5, strlen(c5), &r, &en));
	assert(r == 62.0 && !en);
	const char *c6 = "off";
	assert(rw_da_parse_corner_radius_conf_buf(c6, strlen(c6), &r, &en));
	assert(r == 62.0 && !en);
	const char *c7 = "-1\r\n";
	assert(rw_da_parse_corner_radius_conf_buf(c7, strlen(c7), &r, &en));
	assert(r == 62.0 && !en);

	/* Invalid / empty / comments-only / NULL */
	const char *e1 = "   # only comment\n\t\r\n";
	assert(!rw_da_parse_corner_radius_conf_buf(e1, strlen(e1), &r, &en));
	const char *e2 = "corner_radius = 999\nother_key = 10\n";
	assert(!rw_da_parse_corner_radius_conf_buf(e2, strlen(e2), &r, &en));
	assert(!rw_da_parse_corner_radius_conf_buf(NULL, 10u, &r, &en));
	assert(!rw_da_parse_corner_radius_conf_buf(c1, 0u, &r, &en));

	/* Heap-allocated non-NUL-terminated buffer to catch any OOB read under ASan */
	const char *raw = "corner_radius=20.0";
	size_t n = strlen(raw);
	char *non_nul = (char *)malloc(n);
	assert(non_nul != NULL);
	memcpy(non_nul, raw, n);
	r = -1.0; en = false;
	assert(rw_da_parse_corner_radius_conf_buf(non_nul, n, &r, &en));
	assert(r == 20.0 && en);
	free(non_nul);
}

static void
test_snapshot_frame_and_image_fill(void)
{
	const double bw = 405.333333;
	const double bh = 896.0;

	/* Classic 9:16 portrait (375x667 scaled to bw) inside 405.33x896 -> true */
	assert(rw_da_should_fill_snapshot_frame(0.0, 87.5, bw, 720.95, bw, bh));
	/* Modern slightly shorter iPhone X/15 Pro (393x852 scaled to bw) -> true */
	assert(rw_da_should_fill_snapshot_frame(0.0, 8.6, bw, 878.8, bw, bh));
	/* Top-aligned minor letterbox -> true */
	assert(rw_da_should_fill_snapshot_frame(0.0, 0.0, bw, 820.0, bw, bh));
	/* Small vertical offset fy > 0.5 with nearly full height -> true */
	assert(rw_da_should_fill_snapshot_frame(0.0, 2.0, bw, 892.0, bw, bh));

	/* Already full-bleed -> false */
	assert(!rw_da_should_fill_snapshot_frame(0.0, 0.0, bw, bh, bw, bh));
	/* Landscape 16:9 snapshot inside portrait bounds -> false */
	assert(!rw_da_should_fill_snapshot_frame(0.0, 334.0, bw, 228.0, bw, bh));
	/* Portrait snapshot inside landscape bounds -> false */
	assert(!rw_da_should_fill_snapshot_frame(334.0, 0.0, 228.0, bw, bh, bw));
	/* Landscape 16:9 pillarbox inside landscape card (left/right bars) -> false */
	assert(!rw_da_should_fill_snapshot_frame(87.5, 0.0, 720.95, bw, bh, bw));
	/* Extreme 4:3 letterbox in portrait -> false */
	assert(!rw_da_should_fill_snapshot_frame(0.0, 178.0, bw, 540.0, bw, bh));
	/* Extreme centered narrow ratio even with fy > 0.5 -> false */
	assert(!rw_da_should_fill_snapshot_frame(0.0, 200.0, bw, 496.0, bw, bh));
	/* Small centered PIP -> false */
	assert(!rw_da_should_fill_snapshot_frame(100.0, 200.0, 205.0, 450.0, bw, bh));
	/* Invalid dimensions / NaN / Inf -> false */
	assert(!rw_da_should_fill_snapshot_frame(0.0, 0.0, 0.0, 800.0, bw, bh));
	assert(!rw_da_should_fill_snapshot_frame(0.0, 0.0, bw, 800.0, 0.0, bh));
	assert(!rw_da_should_fill_snapshot_frame(0.0, 10.0, -bw, 800.0, bw, bh));
	assert(!rw_da_should_fill_snapshot_frame(NAN, 10.0, bw, 800.0, bw, bh));
	assert(!rw_da_should_fill_snapshot_frame(0.0, 10.0, bw, INFINITY, bw, bh));

	/* Image aspect-fill helper */
	assert(rw_da_should_aspect_fill_image(750.0, 1334.0, bw, bh));
	assert(rw_da_should_aspect_fill_image(1179.0, 2556.0, bw, bh));
	assert(!rw_da_should_aspect_fill_image(768.0, 1024.0, bw, bh));
	assert(!rw_da_should_aspect_fill_image(1920.0, 1080.0, bw, bh));
	assert(!rw_da_should_aspect_fill_image(0.0, 100.0, bw, bh));
}

static void
test_mg_cachedata_patcher(void)
{
	uint8_t cd[6309];
	size_t patched = 99u;

	/* 1. Canonical 23G90 layout: both -1 -> 36 */
	build_canon_cachedata(cd, sizeof(cd), -1, -1);
	assert(rw_da_patch_mg_cachedata(cd, sizeof(cd), &patched));
	assert(patched == 2u);
	assert(rw_da_read_u32_le(cd + 0x0470u) == 36u);
	assert(rw_da_read_u32_le(cd + 0x15e0u) == 36u);
	/* Ensure 62.0f at 0x0368 and bool array at 0x15e8 remain intact */
	assert(rw_da_read_u32_le(cd + 0x0368u) == 0x42780000u);
	assert(cd[0x15e8u] == 1u && cd[0x15efu] == 1u);

	/* 2. Idempotent second pass -> patched == 0 */
	assert(rw_da_patch_mg_cachedata(cd, sizeof(cd), &patched));
	assert(patched == 0u);

	/* 3. Revert back 36 -> -1 */
	assert(rw_da_patch_mg_cachedata_val(cd, sizeof(cd), 36, -1, &patched));
	assert(patched == 2u);
	assert(rw_da_read_u32_le(cd + 0x0470u) == 0xffffffffu);
	assert(rw_da_read_u32_le(cd + 0x15e0u) == 0xffffffffu);

	/* 4. Fallback shifted offsets */
	uint8_t shifted[6400];
	static const uint8_t one_q[8] = { 1u, 0u, 0u, 0u, 0u, 0u, 0u, 0u };
	memset(shifted, 0, sizeof(shifted));
	memcpy(shifted + 0x0448u, one_q, 8u);
	rw_da_write_u32_le(shifted + 0x0480u, 0xffffffffu);
	for (size_t k = 0u; k < 3u; k++) memcpy(shifted + 0x04b0u + k * 8u, one_q, 8u);
	for (size_t k = 0u; k < 3u; k++) memcpy(shifted + 0x15d0u + k * 8u, one_q, 8u);
	rw_da_write_u32_le(shifted + 0x15f0u, 0xffffffffu);
	for (size_t i = 0u; i < 8u; i++) shifted[0x15f8u + i] = 1u;
	assert(rw_da_patch_mg_cachedata(shifted, sizeof(shifted), &patched));
	assert(patched == 2u);
	assert(rw_da_read_u32_le(shifted + 0x0480u) == 36u);
	assert(rw_da_read_u32_le(shifted + 0x15f0u) == 36u);

	/* 5. Corrupted neighborhood must fail safely without mutating buf */
	uint8_t bad[6309];
	build_canon_cachedata(bad, sizeof(bad), -1, -1);
	bad[0x0448u] = 0x55u; /* break zero neighborhood near slot 1 */
	bad[0x15f4u] = 0x02u; /* break bool <= 1 neighborhood near slot 2 */
	uint8_t bad_orig[6309];
	memcpy(bad_orig, bad, sizeof(bad));
	assert(!rw_da_patch_mg_cachedata(bad, sizeof(bad), &patched));
	assert(patched == 0u);
	assert(memcmp(bad, bad_orig, sizeof(bad)) == 0);

	/* 6. All zeros / NULL / too short */
	memset(bad, 0, sizeof(bad));
	assert(!rw_da_patch_mg_cachedata(bad, sizeof(bad), &patched));
	assert(!rw_da_patch_mg_cachedata(NULL, 6309u, &patched));
	assert(!rw_da_patch_mg_cachedata(bad, 64u, &patched));
}

int
main(void)
{
	test_corner_clamping();
	test_config_file_parsing();
	test_snapshot_frame_and_image_fill();
	test_mg_cachedata_patcher();
	printf("ALL_DISPLAY_ALIGN_HOST_TESTS_PASSED\n");
	return 0;
}
"""


def build_synthetic_mg_bplist(cachedata: bytes, screen_class: int) -> bytes:
    static_info = struct.pack("<IIIfII", 1216, 2688, 495, 3.0, 0, screen_class & 0xffffffff)
    return plistlib.dumps(
        {
            "CacheUUID": "89FC2129-F3A9-4A89-A692-030004C25826",
            "CacheData": cachedata,
            "CacheExtra": {
                "oBbtJ8x+s1q0OkaiocPuog": static_info,
            },
            "CacheVersion": "23G90",
        },
        fmt=plistlib.FMT_BINARY,
    )


def test_mg_cli_end_to_end(cc: str, san: list[str], opt: str, env: dict[str, str], tmp: Path) -> None:
    mg_bin = tmp / f"rw_patch_mg_host_{Path(cc).name}"
    subprocess.run(
        [
            cc, "-std=c11", opt, "-g", "-Wall", "-Wextra", "-Werror",
            *san, f"-I{DA_DIR}", str(MG_C), "-o", str(mg_bin),
        ],
        check=True,
    )

    # Construct synthetic bplist with CacheExtra=36 and CacheData=-1,-1 (mirrors real device state)
    cd = bytearray(6309)
    one_q = b"\x01\x00\x00\x00\x00\x00\x00\x00"
    cd[0x0368:0x036c] = struct.pack("<f", 62.0)
    cd[0x0438:0x0440] = one_q
    cd[0x0470:0x0474] = b"\xff\xff\xff\xff"
    cd[0x04a0:0x04b8] = one_q * 3
    cd[0x15c0:0x15d8] = one_q * 3
    cd[0x15e0:0x15e4] = b"\xff\xff\xff\xff"
    cd[0x15e8:0x15f0] = b"\x01" * 8

    plist_p = tmp / f"mg_synth_{Path(cc).name}.plist"
    raw = build_synthetic_mg_bplist(bytes(cd), 36)
    plist_p.write_bytes(raw)
    orig_len = len(raw)

    r1 = subprocess.run([str(mg_bin), str(plist_p)], env=env, capture_output=True, text=True, check=True)
    assert "PATCHED" in r1.stdout and "cache_extra=already" in r1.stdout and "cache_data=2" in r1.stdout, r1.stdout
    assert plist_p.stat().st_size == orig_len
    parsed = plistlib.loads(plist_p.read_bytes())
    assert struct.unpack_from("<i", parsed["CacheExtra"]["oBbtJ8x+s1q0OkaiocPuog"], 20)[0] == 36
    assert struct.unpack_from("<i", parsed["CacheData"], 0x0470)[0] == 36
    assert struct.unpack_from("<i", parsed["CacheData"], 0x15e0)[0] == 36
    assert struct.unpack_from("<f", parsed["CacheData"], 0x0368)[0] == 62.0

    # Idempotent re-run
    r2 = subprocess.run([str(mg_bin), str(plist_p)], env=env, capture_output=True, text=True, check=True)
    assert "ALREADY_PATCHED" in r2.stdout, r2.stdout

    # Revert both
    r3 = subprocess.run([str(mg_bin), "--revert", str(plist_p)], env=env, capture_output=True, text=True, check=True)
    assert "PATCHED" in r3.stdout and "class=-1" in r3.stdout, r3.stdout
    parsed_rev = plistlib.loads(plist_p.read_bytes())
    assert struct.unpack_from("<i", parsed_rev["CacheExtra"]["oBbtJ8x+s1q0OkaiocPuog"], 20)[0] == -1
    assert struct.unpack_from("<i", parsed_rev["CacheData"], 0x0470)[0] == -1
    assert struct.unpack_from("<i", parsed_rev["CacheData"], 0x15e0)[0] == -1

    # Patch both from -1 -> 36
    r4 = subprocess.run([str(mg_bin), str(plist_p)], env=env, capture_output=True, text=True, check=True)
    assert "PATCHED" in r4.stdout and "cache_extra=1" in r4.stdout and "cache_data=2" in r4.stdout, r4.stdout

    # Optional real-plist copy check if /tmp/siri_diag/MobileGestalt.plist is accessible
    real_mg = Path("/tmp/siri_diag/MobileGestalt.plist")
    if real_mg.is_file():
        real_copy = tmp / f"mg_real_copy_{Path(cc).name}.plist"
        shutil.copy2(real_mg, real_copy)
        rr1 = subprocess.run([str(mg_bin), str(real_copy)], env=env, capture_output=True, text=True, check=True)
        assert "PATCHED" in rr1.stdout and "cache_data=2" in rr1.stdout, rr1.stdout
        assert real_copy.stat().st_size == real_mg.stat().st_size
        rp = plistlib.loads(real_copy.read_bytes())
        assert struct.unpack_from("<i", rp["CacheData"], 0x0470)[0] == 36
        assert struct.unpack_from("<i", rp["CacheData"], 0x15e0)[0] == 36
        assert struct.unpack_from("<f", rp["CacheData"], 0x0368)[0] == 62.0
        rr2 = subprocess.run([str(mg_bin), str(real_copy)], env=env, capture_output=True, text=True, check=True)
        assert "ALREADY_PATCHED" in rr2.stdout, rr2.stdout


def main() -> int:
    print("=== Host Suite: Display Align & MobileGestalt CacheData Patcher ===")
    test_static_invariants()
    compilers = find_compilers()
    with tempfile.TemporaryDirectory(prefix="nx789j_dispalign_") as td:
        tmp = Path(td)
        cpath = tmp / "test_display_align.c"
        cpath.write_text(TEST_C, encoding="utf-8")
        env = dict(os.environ)
        env["ASAN_OPTIONS"] = "detect_leaks=1:halt_on_error=1:abort_on_error=1"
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
                    *san, f"-I{DA_DIR}",
                    str(cpath), "-lm", "-o", str(bin_p),
                ],
                check=True,
            )
            res = subprocess.run([str(bin_p)], env=env, capture_output=True, text=True, check=False)
            if res.returncode != 0 or "ALL_DISPLAY_ALIGN_HOST_TESTS_PASSED" not in res.stdout:
                raise SystemExit(f"Host test failed ({label}): rc={res.returncode}\n{res.stdout}\n{res.stderr}")
            test_mg_cli_end_to_end(cc, san, opt, env, tmp)
            if use_san:
                sanitized += 1
                print(f"  [2/3] ASan+LSan+UBSan -Wall -Wextra -Werror ({label}: {cc}) PASS")
            else:
                print(f"  [2/3] Strict -O2 -Wall -Wextra -Werror ({label}: {cc}) PASS")
        assert sanitized >= 1, "Expected at least one compiler with ASan+UBSan support!"
    print("  [3/3] MobileGestalt CacheExtra + CacheData CLI round-trip & idempotency PASS")
    print("ALL_DISPLAY_ALIGN_HOST_TESTS_OK")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
