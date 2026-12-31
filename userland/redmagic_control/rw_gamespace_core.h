/*
 * rw_gamespace_core.h -- Pure-C Game Space configuration, active runtime state,
 * foreground-transition state machine, non-destructive hardware resolver, and
 * per-game landscape safe-area math for NX789J (RedMagic 10 Pro).
 *
 * ZERO Objective-C / UIKit / system-header dependencies.
 * Tested on host with clang (ASan+LSan+UBSan, -Werror) and gcc (-O2 -Werror).
 */
#ifndef RW_GAMESPACE_CORE_H
#define RW_GAMESPACE_CORE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "rw_control_core.h"

#ifdef __cplusplus
extern "C" {
#endif

#define RW_GAMESPACE_CONF_PATH         "/private/var/hakios/gamespace.conf"
#define RW_GAMESPACE_ACTIVE_PATH       "/private/var/tmp/rw_gamespace_active.state"
#define RW_GAMESPACE_DISABLE_SENTINEL  "/var/jb/.gamespace_disabled"
#define RW_GS_SWITCH_DISABLE_SENTINEL  "/var/jb/.gs_switch_disabled"
#define RW_GS_LOBBY_SAVED_DAILY_PATH   "/private/var/tmp/rw_gs_lobby_daily.state"
#define RW_GS_SAVED_TRIG_MAP_PATH      "/private/var/tmp/rw_gs_saved_trig_map.state"
#define RW_PANEL_ACL_DISABLE_SENTINEL  "/var/jb/.panel_acl_disabled"
#define RW_NOTIFY_GAMESPACE            "com.redwood.gamespace.configChanged"
#define RW_NOTIFY_GS_LOBBY_ENTER       "com.redwood.gamespace.lobbyEnter"
#define RW_NOTIFY_GS_LOBBY_EXIT        "com.redwood.gamespace.lobbyExit"
#define RW_GS_SWITCH_URL               "redmagiccontrol://gamespace"

#define RW_SLIDER_MODE_MUTE            0
#define RW_SLIDER_MODE_GAMESPACE       1

#define RW_GS_MAX_GAMES     32u
#define RW_GS_BID_MAX       96u
#define RW_GS_NAME_MAX      64u

/* Compare modes on the same hardware scale. A governor cap is not a
 * full-scale reading. Prime L0 comes from the NX789J SCMI boot log. */
static inline double rw_gs_frequency_fraction(int current, int floor, int ceiling)
{
    if (ceiling <= floor || current <= floor) return 0;
    if (current >= ceiling) return 1;
    return ((double)current - floor) / ((double)ceiling - floor);
}

#define RW_GS_FS_OFF                   0
#define RW_GS_FS_LANDSCAPE_KEEP_BOTTOM 1
#define RW_GS_FS_FULL_ALL              2
#define RW_GS_FS_MARGIN_MAX            24

typedef enum {
	RW_GS_ACT_NONE   = 0,
	RW_GS_ACT_ENTER  = 1,
	RW_GS_ACT_SWITCH = 2,
	RW_GS_ACT_EXIT   = 3,
} rw_gs_action_t;

typedef struct {
	char bundle_id[RW_GS_BID_MAX];
	char display_name[RW_GS_NAME_MAX];
	int  enabled;      /* 0/1 */
	int  perf_mode;    /* -1=follow daily, 0..3=eco/balanced/rise/diablo */
	int  fan_policy;   /* -1=follow preset/daily, 0..3=off/quiet/auto/manual */
	int  fan_duty;     /* 35..100 (used when fan_policy==manual) */
	int  rgb_mode;     /* -1=follow preset/daily, 0..5 */
	int      fs_mode;      /* 0=stock, 1=landscape keep bottom, 2=full all */
	int      fs_margin_pt; /* 0..24 pt */
	int      trig_mode;    /* -1=follow global/auto-on, 0=off, 1=custom coords */
	uint32_t trig_lx;      /* portrait px 0..1215 */
	uint32_t trig_ly;      /* portrait px 0..2687 */
	uint32_t trig_rx;      /* portrait px 0..1215 */
	uint32_t trig_ry;      /* portrait px 0..2687 */
} rw_gs_game_t;

typedef struct {
	int          enabled;      /* 0/1 master switch */
	int          auto_restore; /* 0/1 restore daily cfg on exit/lock/screen off */
	int          slider_mode;  /* 0=iOS Mute, 1=RedMagic Game Space */
	size_t       count;
	rw_gs_game_t games[RW_GS_MAX_GAMES];
} rw_gs_cfg_t;

typedef struct {
	bool chg_valid;
	int  bypass_mode;    /* 0=off, 1=manual, 2=game auto (hw.nx789j_chg_bypass) */
	int  bypass_active;  /* 0/1 live active state */
	int  limit_soc;      /* 0 or 50..100 (hw.nx789j_chg_limit_soc) */
	int  fcc_live_ma;

	bool audio_valid;
	int  lowlat_mode;    /* 0=off, 1=force(always), 2=auto (hw.nx789j_audio_lowlat) */
	int  lowlat_active;  /* 0/1 live active state */

	bool disp_valid;
	int  panel_hz;       /* 60/90/120 (hw.nx789j_panel_hz) */
	int  panel_hbm;      /* 0=off, 1=on, 2=auto (hw.nx789j_panel_hbm) */
	int  hbm_active;     /* 0/1 live active state */

	bool therm_valid;
	int  therm_smooth;   /* 0/1 (hw.nx789j_therm_smooth) */
	int  therm_tier;     /* 0..6 (W66 thermal tier) */
	int  therm_batt_dc;
	int  therm_soc_dc;
	int  therm_gpu_dc;
	int  therm_fan_pct;

	bool     game_pace_valid;
	int      game_pace_en;        /* 0/1 (hw.nx789j_game_pace) */
	int      game_pace_band;      /* 0/30/60/90/120 */
	int      game_pace_cap_mhz;   /* 0 or active MHz ceiling */
	uint64_t game_pace_ddr_saved; /* DDR peak relax ticks */

	bool     trig_valid;
	int      trig_ready;          /* 0/1 (hw.nx789j_triggers_stats) */
	int      trig_en;             /* 0/1 */
	int      trig_mode;           /* 1=Active, 2=Sleep */
	int      trig_sar0_ok;        /* 0/1 */
	int      trig_sar1_ok;        /* 0/1 */
	int      trig_l_diff;
	int      trig_r_diff;
	uint32_t trig_l_pr;
	uint32_t trig_r_pr;
	uint32_t trig_lx;
	uint32_t trig_ly;
	uint32_t trig_rx;
	uint32_t trig_ry;
	uint32_t trig_aot;
} rw_gs_dock_telem_t;

#define RW_GS_TRIG_FB_W 1216u
#define RW_GS_TRIG_FB_H 2688u
#define RW_GS_TRIG_DEF_LX 260u
#define RW_GS_TRIG_DEF_LY 520u
#define RW_GS_TRIG_DEF_RX 260u
#define RW_GS_TRIG_DEF_RY 2168u

typedef enum {
	RW_GS_SW_NONE  = 0,
	RW_GS_SW_ENTER = 1,
	RW_GS_SW_EXIT  = 2,
} rw_gs_sw_action_t;

typedef struct {
	bool     initialized;
	uint64_t last_seq;
	int      last_on;
	bool     in_lobby;
} rw_gs_sw_state_t;

typedef struct {
	int  active;
	char bundle_id[RW_GS_BID_MAX];
	int  perf_mode;
	int  fan_policy;
	int  fan_duty;
	int  rgb_mode;
	int  fs_mode;
	int  fs_margin_pt;
} rw_gs_active_t;

static inline bool
rw_gs_is_finite(double v)
{
	return (v == v) && ((v - v) == 0.0);
}

static inline bool
rw_gs_valid_bundle_id(const char *bid)
{
	size_t len;
	bool has_dot = false;

	if (bid == NULL || bid[0] == '\0') {
		return false;
	}
	len = strlen(bid);
	if (len >= RW_GS_BID_MAX) {
		return false;
	}
	if (bid[0] == '.' || bid[len - 1u] == '.') {
		return false;
	}
	for (size_t i = 0u; i < len; i++) {
		unsigned char c = (unsigned char)bid[i];
		bool ok = (c >= 'A' && c <= 'Z') ||
		          (c >= 'a' && c <= 'z') ||
		          (c >= '0' && c <= '9') ||
		          c == '.' || c == '_' || c == '-';
		if (!ok) {
			return false;
		}
		if (c == '.') {
			if (i > 0u && bid[i - 1u] == '.') {
				return false;
			}
			has_dot = true;
		}
	}
	return has_dot;
}

static inline void
rw_gs_sanitize_name(const char *in, char *out, size_t cap)
{
	size_t n = 0u;

	if (out == NULL || cap == 0u) {
		return;
	}
	memset(out, 0, cap);
	if (in == NULL) {
		return;
	}
	while (in[n] != '\0' && n + 1u < cap) {
		unsigned char c = (unsigned char)in[n];
		if (c == '|' || c == '\r' || c == '\n' || c == '\t' || c < 0x20u) {
			out[n] = ' ';
		} else {
			out[n] = (char)c;
		}
		n++;
	}
	out[n] = '\0';
	while (n > 0u && out[n - 1u] == ' ') {
		out[--n] = '\0';
	}
	size_t start = 0u;
	while (out[start] == ' ') {
		start++;
	}
	if (start > 0u) {
		memmove(out, out + start, n - start + 1u);
	}
	/* Avoid leaving a truncated UTF-8 continuation sequence at the end. */
	n = strlen(out);
	if (n > 0u && (((unsigned char)in[start + n] & 0xC0u) == 0x80u)) {
		while (n > 0u && (((unsigned char)out[n - 1u] & 0xC0u) == 0x80u)) {
			n--;
		}
		if (n > 0u && ((unsigned char)out[n - 1u] >= 0xC0u)) {
			n--;
		}
		out[n] = '\0';
	}
}

static inline void
rw_gs_game_clamp(rw_gs_game_t *g)
{
	char tmp[RW_GS_NAME_MAX];

	if (g == NULL) {
		return;
	}
	g->bundle_id[RW_GS_BID_MAX - 1u] = '\0';
	size_t blen = strlen(g->bundle_id);
	memset(g->bundle_id + blen, 0, sizeof(g->bundle_id) - blen);
	rw_gs_sanitize_name(g->display_name, tmp, sizeof(tmp));
	memcpy(g->display_name, tmp, sizeof(g->display_name));
	g->enabled      = g->enabled ? 1 : 0;
	g->perf_mode    = rw_ctrl_clamp_int(g->perf_mode, -1, RW_PERF_DIABLO);
	g->fan_policy   = rw_ctrl_clamp_int(g->fan_policy, -1, RW_FAN_POLICY_MANUAL);
	g->fan_duty     = rw_ctrl_clamp_int(g->fan_duty, RW_FAN_DUTY_MIN_RUN, RW_FAN_DUTY_MAX);
	g->rgb_mode     = rw_ctrl_clamp_int(g->rgb_mode, -1, 5);
	g->fs_mode      = rw_ctrl_clamp_int(g->fs_mode, RW_GS_FS_OFF, RW_GS_FS_FULL_ALL);
	g->fs_margin_pt = rw_ctrl_clamp_int(g->fs_margin_pt, 0, RW_GS_FS_MARGIN_MAX);
	if (g->trig_mode < -1 || g->trig_mode > 1) {
		g->trig_mode = -1;
	}
	if (g->trig_lx == 0u && g->trig_ly == 0u && g->trig_rx == 0u && g->trig_ry == 0u) {
		g->trig_lx = 260u;
		g->trig_ly = 520u;
		g->trig_rx = 260u;
		g->trig_ry = 2168u;
	} else {
		if (g->trig_lx >= 1216u) g->trig_lx = 1215u;
		if (g->trig_ly >= 2688u) g->trig_ly = 2687u;
		if (g->trig_rx >= 1216u) g->trig_rx = 1215u;
		if (g->trig_ry >= 2688u) g->trig_ry = 2687u;
	}
}

static inline void
rw_gs_cfg_empty(rw_gs_cfg_t *cfg)
{
	if (cfg == NULL) {
		return;
	}
	memset(cfg, 0, sizeof(*cfg));
	cfg->enabled = 1;
	cfg->auto_restore = 1;
	cfg->slider_mode = RW_SLIDER_MODE_MUTE;
	cfg->count = 0u;
}

static inline void
rw_gs_cfg_defaults(rw_gs_cfg_t *cfg)
{
	if (cfg == NULL) {
		return;
	}
	rw_gs_cfg_empty(cfg);
	rw_gs_game_t *g = &cfg->games[0];
	snprintf(g->bundle_id, sizeof(g->bundle_id), "%s", "com.tencent.smoba");
	rw_gs_sanitize_name("\xe7\x8e\x8b\xe8\x80\x85\xe8\x8d\xa3\xe8\x80\x80",
	    g->display_name, sizeof(g->display_name)); /* 王者荣耀 */
	g->enabled      = 1;
	g->perf_mode    = RW_PERF_RISE;
	g->fan_policy   = RW_FAN_POLICY_AUTO;
	g->fan_duty     = 75;
	g->rgb_mode     = 4; /* 电竞流光 */
	g->fs_mode      = RW_GS_FS_LANDSCAPE_KEEP_BOTTOM;
	g->fs_margin_pt = 0;
	g->trig_mode    = -1;
	g->trig_lx      = 260u;
	g->trig_ly      = 520u;
	g->trig_rx      = 260u;
	g->trig_ry      = 2168u;
	cfg->count      = 1u;
}

static inline int
rw_gs_cfg_find(const rw_gs_cfg_t *cfg, const char *bid)
{
	if (cfg == NULL || bid == NULL || bid[0] == '\0') {
		return -1;
	}
	size_t n = (cfg->count <= RW_GS_MAX_GAMES) ? cfg->count : RW_GS_MAX_GAMES;
	for (size_t i = 0u; i < n; i++) {
		if (strcmp(cfg->games[i].bundle_id, bid) == 0) {
			return (int)i;
		}
	}
	return -1;
}

static inline bool
rw_gs_cfg_upsert(rw_gs_cfg_t *cfg, const rw_gs_game_t *game)
{
	rw_gs_game_t clean;
	int idx;

	if (cfg == NULL || game == NULL || !rw_gs_valid_bundle_id(game->bundle_id)) {
		return false;
	}
	clean = *game;
	rw_gs_game_clamp(&clean);
	idx = rw_gs_cfg_find(cfg, clean.bundle_id);
	if (idx >= 0) {
		cfg->games[idx] = clean;
		return true;
	}
	if (cfg->count >= RW_GS_MAX_GAMES) {
		return false;
	}
	cfg->games[cfg->count++] = clean;
	return true;
}

static inline bool
rw_gs_cfg_remove(rw_gs_cfg_t *cfg, const char *bid)
{
	int idx;

	if (cfg == NULL || bid == NULL || bid[0] == '\0') {
		return false;
	}
	idx = rw_gs_cfg_find(cfg, bid);
	if (idx < 0) {
		return false;
	}
	size_t pos = (size_t)idx;
	for (size_t i = pos; i + 1u < cfg->count; i++) {
		cfg->games[i] = cfg->games[i + 1u];
	}
	cfg->count--;
	memset(&cfg->games[cfg->count], 0, sizeof(cfg->games[cfg->count]));
	return true;
}

static inline int
rw_gs_cfg_format(const rw_gs_cfg_t *cfg, char *buf, size_t sz)
{
	int off;
	size_t n;

	if (cfg == NULL || buf == NULL || sz == 0u) {
		return -1;
	}
	off = snprintf(buf, sz,
	    "# NX789J RedMagic Game Space configuration\n"
	    "enabled=%d\n"
	    "auto_restore=%d\n"
	    "slider_mode=%d\n",
	    cfg->enabled ? 1 : 0,
	    cfg->auto_restore ? 1 : 0,
	    (cfg->slider_mode == RW_SLIDER_MODE_GAMESPACE) ? 1 : 0);
	if (off <= 0 || (size_t)off >= sz) {
		return -1;
	}
	n = (cfg->count <= RW_GS_MAX_GAMES) ? cfg->count : RW_GS_MAX_GAMES;
	for (size_t i = 0u; i < n; i++) {
		rw_gs_game_t g = cfg->games[i];
		if (!rw_gs_valid_bundle_id(g.bundle_id)) {
			continue;
		}
		rw_gs_game_clamp(&g);
		int w;
		if (g.trig_mode != -1) {
			w = snprintf(buf + off, sz - (size_t)off,
			    "game=%s|%s|%d|%d|%d|%d|%d|%d|%d|%d|%u|%u|%u|%u\n",
			    g.bundle_id, g.display_name,
			    g.enabled, g.perf_mode, g.fan_policy, g.fan_duty,
			    g.rgb_mode, g.fs_mode, g.fs_margin_pt,
			    g.trig_mode, g.trig_lx, g.trig_ly, g.trig_rx, g.trig_ry);
		} else {
			w = snprintf(buf + off, sz - (size_t)off,
			    "game=%s|%s|%d|%d|%d|%d|%d|%d|%d\n",
			    g.bundle_id, g.display_name,
			    g.enabled, g.perf_mode, g.fan_policy, g.fan_duty,
			    g.rgb_mode, g.fs_mode, g.fs_margin_pt);
		}
		if (w <= 0 || (size_t)w >= sz - (size_t)off) {
			return -1;
		}
		off += w;
	}
	return off;
}

static inline bool
rw_gs_parse_game_line(const char *val, rw_gs_game_t *out)
{
	const char *fields[14];
	size_t flens[14];
	const char *p = val;
	char tmp[RW_GS_BID_MAX];
	int iv;
	int nfields = 0;

	if (val == NULL || out == NULL) {
		return false;
	}
	for (int f = 0; f < 14; f++) {
		fields[f] = p;
		const char *bar = strchr(p, '|');
		if (bar == NULL) {
			flens[f] = strlen(p);
			nfields = f + 1;
			break;
		}
		if (f == 13) {
			/* Reject malformed lines with 15+ fields. */
			return false;
		}
		flens[f] = (size_t)(bar - p);
		p = bar + 1;
		nfields = f + 1;
	}
	if (nfields != 9 && nfields != 14) {
		return false;
	}
	if (flens[0] == 0u || flens[0] >= RW_GS_BID_MAX || flens[1] >= RW_GS_NAME_MAX) {
		return false;
	}
	memset(out, 0, sizeof(*out));
	out->trig_mode = -1;
	out->trig_lx = 260u;
	out->trig_ly = 520u;
	out->trig_rx = 260u;
	out->trig_ry = 2168u;
	memcpy(out->bundle_id, fields[0], flens[0]);
	out->bundle_id[flens[0]] = '\0';
	if (!rw_gs_valid_bundle_id(out->bundle_id)) {
		return false;
	}
	memcpy(out->display_name, fields[1], flens[1]);
	out->display_name[flens[1]] = '\0';

	int *targets[7] = {
		&out->enabled,
		&out->perf_mode,
		&out->fan_policy,
		&out->fan_duty,
		&out->rgb_mode,
		&out->fs_mode,
		&out->fs_margin_pt,
	};
	for (int i = 0; i < 7; i++) {
		size_t fl = flens[i + 2];
		if (fl == 0u || fl >= 16u) {
			return false;
		}
		memcpy(tmp, fields[i + 2], fl);
		tmp[fl] = '\0';
		if (!rw_ctrl_parse_i32(tmp, &iv)) {
			return false;
		}
		*targets[i] = iv;
	}
	if (nfields == 14) {
		int tvals[5] = { -1, 260, 520, 260, 2168 };
		for (int i = 0; i < 5; i++) {
			size_t fl = flens[9 + i];
			if (fl == 0u || fl >= 16u) {
				return false;
			}
			memcpy(tmp, fields[9 + i], fl);
			tmp[fl] = '\0';
			if (!rw_ctrl_parse_i32(tmp, &iv)) {
				return false;
			}
			tvals[i] = iv;
		}
		out->trig_mode = tvals[0];
		out->trig_lx = (tvals[1] > 0) ? (uint32_t)tvals[1] : 0u;
		out->trig_ly = (tvals[2] > 0) ? (uint32_t)tvals[2] : 0u;
		out->trig_rx = (tvals[3] > 0) ? (uint32_t)tvals[3] : 0u;
		out->trig_ry = (tvals[4] > 0) ? (uint32_t)tvals[4] : 0u;
	}
	rw_gs_game_clamp(out);
	return true;
}

static inline bool
rw_gs_cfg_parse(const char *text, rw_gs_cfg_t *cfg)
{
	const char *p;
	int matched = 0;

	if (cfg == NULL) {
		return false;
	}
	rw_gs_cfg_empty(cfg);
	if (text == NULL || text[0] == '\0') {
		return false;
	}

	p = text;
	while (*p != '\0') {
		char key[32];
		char val[256];
		const char *line_start, *line_end, *eq;
		size_t klen, vlen;
		int iv;

		while (*p == ' ' || *p == '\t' || *p == '\r' || *p == '\n') p++;
		if (*p == '\0') break;
		line_start = p;
		while (*p != '\0' && *p != '\n' && *p != '\r') p++;
		line_end = p;
		while (line_end > line_start && (line_end[-1] == ' ' || line_end[-1] == '\t')) line_end--;
		if (*line_start == '#' || *line_start == ';') continue;
		eq = (const char *)memchr(line_start, '=', (size_t)(line_end - line_start));
		if (eq == NULL || eq == line_start || eq + 1 >= line_end) continue;
		klen = (size_t)(eq - line_start);
		vlen = (size_t)(line_end - (eq + 1));
		if (klen >= sizeof(key) || vlen >= sizeof(val)) continue;
		memcpy(key, line_start, klen);
		key[klen] = '\0';
		memcpy(val, eq + 1, vlen);
		val[vlen] = '\0';

		if (strcmp(key, "enabled") == 0 && rw_ctrl_parse_i32(val, &iv)) {
			cfg->enabled = iv ? 1 : 0;
			matched++;
		} else if (strcmp(key, "auto_restore") == 0 && rw_ctrl_parse_i32(val, &iv)) {
			cfg->auto_restore = iv ? 1 : 0;
			matched++;
		} else if (strcmp(key, "slider_mode") == 0 && rw_ctrl_parse_i32(val, &iv)) {
			cfg->slider_mode = (iv == RW_SLIDER_MODE_GAMESPACE) ? 1 : 0;
			matched++;
		} else if (strcmp(key, "game") == 0) {
			rw_gs_game_t g;
			if (rw_gs_parse_game_line(val, &g) && rw_gs_cfg_upsert(cfg, &g)) {
				matched++;
			}
		}
	}
	return matched > 0;
}

static inline int
rw_gs_active_format(const rw_gs_active_t *st, char *buf, size_t sz)
{
	if (st == NULL || buf == NULL || sz == 0u) {
		return -1;
	}
	return snprintf(buf, sz,
	    "active=%d\n"
	    "bundle_id=%s\n"
	    "perf_mode=%d\n"
	    "fan_policy=%d\n"
	    "fan_duty=%d\n"
	    "rgb_mode=%d\n"
	    "fs_mode=%d\n"
	    "fs_margin_pt=%d\n",
	    st->active ? 1 : 0,
	    st->bundle_id,
	    st->perf_mode,
	    st->fan_policy,
	    st->fan_duty,
	    st->rgb_mode,
	    st->fs_mode,
	    st->fs_margin_pt);
}

static inline bool
rw_gs_active_parse(const char *text, rw_gs_active_t *st)
{
	const char *p;
	int matched = 0;

	if (st == NULL) {
		return false;
	}
	memset(st, 0, sizeof(*st));
	st->fan_duty = 75;
	if (text == NULL || text[0] == '\0') {
		return false;
	}
	p = text;
	while (*p != '\0') {
		char key[32];
		char val[RW_GS_BID_MAX + 16u];
		const char *line_start, *line_end, *eq;
		size_t klen, vlen;
		int iv;

		while (*p == ' ' || *p == '\t' || *p == '\r' || *p == '\n') p++;
		if (*p == '\0') break;
		line_start = p;
		while (*p != '\0' && *p != '\n' && *p != '\r') p++;
		line_end = p;
		while (line_end > line_start && (line_end[-1] == ' ' || line_end[-1] == '\t')) line_end--;
		eq = (const char *)memchr(line_start, '=', (size_t)(line_end - line_start));
		if (eq == NULL || eq == line_start || eq + 1 >= line_end) continue;
		klen = (size_t)(eq - line_start);
		vlen = (size_t)(line_end - (eq + 1));
		if (klen >= sizeof(key) || vlen >= sizeof(val)) continue;
		memcpy(key, line_start, klen);
		key[klen] = '\0';
		memcpy(val, eq + 1, vlen);
		val[vlen] = '\0';

		if (strcmp(key, "active") == 0 && rw_ctrl_parse_i32(val, &iv)) {
			st->active = iv ? 1 : 0; matched++;
		} else if (strcmp(key, "bundle_id") == 0 && vlen < RW_GS_BID_MAX) {
			if (rw_gs_valid_bundle_id(val)) {
				memcpy(st->bundle_id, val, vlen + 1u);
				matched++;
			}
		} else if (strcmp(key, "perf_mode") == 0 && rw_ctrl_parse_i32(val, &iv)) {
			st->perf_mode = rw_ctrl_clamp_int(iv, RW_PERF_ECO, RW_PERF_DIABLO); matched++;
		} else if (strcmp(key, "fan_policy") == 0 && rw_ctrl_parse_i32(val, &iv)) {
			st->fan_policy = rw_ctrl_clamp_int(iv, RW_FAN_POLICY_OFF, RW_FAN_POLICY_MANUAL); matched++;
		} else if (strcmp(key, "fan_duty") == 0 && rw_ctrl_parse_i32(val, &iv)) {
			st->fan_duty = rw_ctrl_clamp_int(iv, RW_FAN_DUTY_MIN_RUN, RW_FAN_DUTY_MAX); matched++;
		} else if (strcmp(key, "rgb_mode") == 0 && rw_ctrl_parse_i32(val, &iv)) {
			st->rgb_mode = rw_ctrl_clamp_int(iv, 0, 5); matched++;
		} else if (strcmp(key, "fs_mode") == 0 && rw_ctrl_parse_i32(val, &iv)) {
			st->fs_mode = rw_ctrl_clamp_int(iv, RW_GS_FS_OFF, RW_GS_FS_FULL_ALL); matched++;
		} else if (strcmp(key, "fs_margin_pt") == 0 && rw_ctrl_parse_i32(val, &iv)) {
			st->fs_margin_pt = rw_ctrl_clamp_int(iv, 0, RW_GS_FS_MARGIN_MAX); matched++;
		}
	}
	if (!st->active || st->bundle_id[0] == '\0') {
		st->active = 0;
	}
	return matched > 0;
}

/*
 * Resolve temporary effective hardware configuration for a game WITHOUT mutating `daily`.
 */
static inline void
rw_gs_resolve_effective_cfg(
    const rw_control_cfg_t *daily,
    const rw_gs_game_t *game,
    rw_control_cfg_t *eff_out)
{
	rw_gs_game_t g;

	if (daily == NULL || eff_out == NULL) {
		return;
	}
	*eff_out = *daily;
	rw_control_cfg_clamp(eff_out);
	if (game == NULL) {
		return;
	}
	g = *game;
	rw_gs_game_clamp(&g);

	if (g.perf_mode >= 0) {
		rw_control_apply_scene_preset(eff_out, (rw_perf_mode_t)g.perf_mode);
	}
	if (g.fan_policy >= 0) {
		eff_out->fan_policy = g.fan_policy;
		if (g.fan_policy == RW_FAN_POLICY_MANUAL) {
			eff_out->fan_manual_duty = g.fan_duty;
		}
	}
	if (g.rgb_mode >= 0) {
		eff_out->rgb_mode = g.rgb_mode;
		if (g.rgb_mode > 0) {
			if (eff_out->rgb_bright < 180) {
				eff_out->rgb_bright = 200;
			}
			if (eff_out->rgb_zones == 0) {
				eff_out->rgb_zones = RW_RGB_ZONE_ALL;
			}
		}
	}
	rw_control_cfg_clamp(eff_out);
}

static inline rw_gs_action_t
rw_gs_eval_transition(
    const rw_gs_cfg_t *cfg,
    bool disabled,
    bool screen_off,
    bool locked,
    const char *front_bid,
    const char *cur_active_bid,
    uint64_t cfg_gen,
    uint64_t applied_gen,
    int *out_game_idx)
{
	bool has_active = (cur_active_bid != NULL && cur_active_bid[0] != '\0');
	bool has_front = (front_bid != NULL && front_bid[0] != '\0');

	if (out_game_idx != NULL) {
		*out_game_idx = -1;
	}
	if (cfg == NULL || disabled || !cfg->enabled) {
		return has_active ? RW_GS_ACT_EXIT : RW_GS_ACT_NONE;
	}
	if (screen_off || locked || !has_front) {
		return (has_active && cfg->auto_restore) ? RW_GS_ACT_EXIT : RW_GS_ACT_NONE;
	}
	int idx = rw_gs_cfg_find(cfg, front_bid);
	if (idx >= 0 && cfg->games[idx].enabled) {
		if (out_game_idx != NULL) {
			*out_game_idx = idx;
		}
		if (!has_active) {
			return RW_GS_ACT_ENTER;
		}
		if (strcmp(cur_active_bid, front_bid) != 0 || cfg_gen != applied_gen) {
			return RW_GS_ACT_SWITCH;
		}
		return RW_GS_ACT_NONE;
	}
	return (has_active && cfg->auto_restore) ? RW_GS_ACT_EXIT : RW_GS_ACT_NONE;
}

static inline double
rw_gs_min_nonneg_inset(double orig, double cap)
{
	if (!rw_gs_is_finite(orig) || orig <= 0.0) {
		return 0.0;
	}
	return (orig < cap) ? orig : cap;
}

static inline void
rw_gs_transform_landscape_insets(
    double top,
    double left,
    double bottom,
    double right,
    int fs_mode,
    int fs_margin_pt,
    double *out_top,
    double *out_left,
    double *out_bottom,
    double *out_right)
{
	double t = rw_gs_is_finite(top) ? top : 0.0;
	double l = rw_gs_is_finite(left) ? left : 0.0;
	double b = rw_gs_is_finite(bottom) ? bottom : 0.0;
	double r = rw_gs_is_finite(right) ? right : 0.0;
	double margin = (double)rw_ctrl_clamp_int(fs_margin_pt, 0, RW_GS_FS_MARGIN_MAX);
	int mode = rw_ctrl_clamp_int(fs_mode, RW_GS_FS_OFF, RW_GS_FS_FULL_ALL);

	if (mode == RW_GS_FS_LANDSCAPE_KEEP_BOTTOM) {
		l = rw_gs_min_nonneg_inset(l, margin);
		r = rw_gs_min_nonneg_inset(r, margin);
	} else if (mode == RW_GS_FS_FULL_ALL) {
		t = rw_gs_min_nonneg_inset(t, margin);
		l = rw_gs_min_nonneg_inset(l, margin);
		b = rw_gs_min_nonneg_inset(b, margin);
		r = rw_gs_min_nonneg_inset(r, margin);
	}
	if (out_top != NULL) *out_top = t;
	if (out_left != NULL) *out_left = l;
	if (out_bottom != NULL) *out_bottom = b;
	if (out_right != NULL) *out_right = r;
}

/* ---- W27 Hardware Dock Validation Helpers ----------------------------------------------------- */

static inline bool
rw_gs_valid_slider_mode(int v)
{
	return (v == RW_SLIDER_MODE_MUTE || v == RW_SLIDER_MODE_GAMESPACE);
}

static inline bool
rw_gs_valid_bypass(int v)
{
	return (v >= 0 && v <= 2);
}

static inline bool
rw_gs_valid_lowlat(int v)
{
	return (v >= 0 && v <= 2);
}

/* Kernel hw.nx789j_audio_lowlat uses 0=off, 1=force(always), 2=auto.
 * UI segmented control uses 0=off ("关"), 1=auto ("自动"), 2=always ("常开"). */
static inline int
rw_gs_lowlat_kernel_to_ui(int k)
{
	if (k == 2) return 1;
	if (k == 1) return 2;
	return 0;
}

static inline int
rw_gs_lowlat_ui_to_kernel(int u)
{
	if (u == 1) return 2;
	if (u == 2) return 1;
	return 0;
}

static inline bool
rw_gs_valid_hz(int v)
{
	return (v == 60 || v == 90 || v == 120);
}

static inline bool
rw_gs_valid_hbm(int v)
{
	return (v >= 0 && v <= 2);
}

static inline bool
rw_gs_valid_limit_soc(int v)
{
	return (v == 0 || (v >= 50 && v <= 100));
}

static inline bool
rw_gs_valid_game_pace(int v)
{
	return (v == 0 || v == 1);
}

/* ---- W27 Hardware Dock Telemetry Parsers ------------------------------------------------------ */

static inline void
rw_gs_dock_init(rw_gs_dock_telem_t *d)
{
	if (d == NULL) return;
	memset(d, 0, sizeof(*d));
	d->panel_hz = 120;
	d->therm_batt_dc = -2730;
	d->therm_soc_dc = -2730;
	d->therm_gpu_dc = -2730;
	d->game_pace_en = 1;
	d->trig_mode = 2;
	d->trig_lx = RW_GS_TRIG_DEF_LX;
	d->trig_ly = RW_GS_TRIG_DEF_LY;
	d->trig_rx = RW_GS_TRIG_DEF_RX;
	d->trig_ry = RW_GS_TRIG_DEF_RY;
}

static inline void
rw_gs_chg_cb(const char *k, const char *v, void *ctx)
{
	rw_gs_dock_telem_t *d = (rw_gs_dock_telem_t *)ctx;
	int iv;
	if (strcmp(k, "mode") == 0) {
		/* W62 format: mode=%u(%s) */
		char num[16];
		size_t n = 0;
		while (v[n] >= '0' && v[n] <= '9' && n + 1 < sizeof(num)) {
			num[n] = v[n];
			n++;
		}
		num[n] = '\0';
		if (n > 0 && rw_ctrl_parse_i32(num, &iv) && rw_gs_valid_bypass(iv)) {
			d->bypass_mode = iv;
			d->chg_valid = true;
		}
	} else if (strcmp(k, "active") == 0 && rw_ctrl_parse_i32(v, &iv)) {
		d->bypass_active = iv ? 1 : 0;
		d->chg_valid = true;
	} else if (strcmp(k, "limit_soc") == 0 && rw_ctrl_parse_i32(v, &iv)) {
		d->limit_soc = rw_gs_valid_limit_soc(iv) ? iv : 0;
		d->chg_valid = true;
	} else if (strcmp(k, "fcc_live_ma") == 0 && rw_ctrl_parse_i32(v, &iv)) {
		d->fcc_live_ma = iv;
	}
}

static inline bool
rw_gs_parse_chg_stats(const char *s, rw_gs_dock_telem_t *d)
{
	if (s == NULL || d == NULL) return false;
	d->chg_valid = false;
	rw_ctrl_iter_kv(s, rw_gs_chg_cb, d);
	return d->chg_valid;
}

static inline void
rw_gs_audio_w63_cb(const char *k, const char *v, void *ctx)
{
	rw_gs_dock_telem_t *d = (rw_gs_dock_telem_t *)ctx;
	int iv;
	if (strcmp(k, "ll_mode") == 0 && rw_ctrl_parse_i32(v, &iv) && rw_gs_valid_lowlat(iv)) {
		d->lowlat_mode = iv;
		d->audio_valid = true;
	} else if (strcmp(k, "ll_act") == 0 && rw_ctrl_parse_i32(v, &iv)) {
		d->lowlat_active = iv ? 1 : 0;
		d->audio_valid = true;
	}
}

static inline bool
rw_gs_parse_audio_w63_stats(const char *s, rw_gs_dock_telem_t *d)
{
	if (s == NULL || d == NULL) return false;
	d->audio_valid = false;
	rw_ctrl_iter_kv(s, rw_gs_audio_w63_cb, d);
	return d->audio_valid;
}

static inline void
rw_gs_disp_w65_cb(const char *k, const char *v, void *ctx)
{
	rw_gs_dock_telem_t *d = (rw_gs_dock_telem_t *)ctx;
	int iv;
	if (strcmp(k, "hz") == 0 && rw_ctrl_parse_i32(v, &iv) && iv > 0) {
		d->panel_hz = iv;
		d->disp_valid = true;
	} else if (strcmp(k, "hbm") == 0 && rw_ctrl_parse_i32(v, &iv) && rw_gs_valid_hbm(iv)) {
		d->panel_hbm = iv;
		d->disp_valid = true;
	} else if (strcmp(k, "act") == 0 && rw_ctrl_parse_i32(v, &iv)) {
		d->hbm_active = iv ? 1 : 0;
		d->disp_valid = true;
	}
}

static inline bool
rw_gs_parse_disp_w65_stats(const char *s, rw_gs_dock_telem_t *d)
{
	if (s == NULL || d == NULL) return false;
	d->disp_valid = false;
	rw_ctrl_iter_kv(s, rw_gs_disp_w65_cb, d);
	return d->disp_valid;
}

static inline void
rw_gs_therm_w66_cb(const char *k, const char *v, void *ctx)
{
	rw_gs_dock_telem_t *d = (rw_gs_dock_telem_t *)ctx;
	int a, b;
	if (strcmp(k, "smooth") == 0 && rw_ctrl_parse_i32(v, &a)) {
		d->therm_smooth = a ? 1 : 0;
		d->therm_valid = true;
	} else if (strcmp(k, "tier") == 0 && rw_ctrl_parse_pair_i32(v, &a, &b)) {
		d->therm_tier = rw_ctrl_clamp_int(a, 0, 6);
		d->therm_valid = true;
	} else if (strcmp(k, "batt_dc") == 0 && rw_ctrl_parse_i32(v, &a)) {
		d->therm_batt_dc = a;
		d->therm_valid = true;
	} else if (strcmp(k, "soc_dc") == 0 && rw_ctrl_parse_i32(v, &a)) {
		d->therm_soc_dc = a;
	} else if (strcmp(k, "gpu_dc") == 0 && rw_ctrl_parse_i32(v, &a)) {
		d->therm_gpu_dc = a;
	} else if (strcmp(k, "fan") == 0 && rw_ctrl_parse_i32(v, &a)) {
		d->therm_fan_pct = rw_ctrl_clamp_int(a, 0, 100);
	}
}

static inline bool
rw_gs_parse_therm_w66_stats(const char *s, rw_gs_dock_telem_t *d)
{
	if (s == NULL || d == NULL) return false;
	d->therm_valid = false;
	rw_ctrl_iter_kv(s, rw_gs_therm_w66_cb, d);
	return d->therm_valid;
}

static inline void
rw_gs_game_pace_w73_cb(const char *k, const char *v, void *ctx)
{
	rw_gs_dock_telem_t *d = (rw_gs_dock_telem_t *)ctx;
	int iv;
	if (strcmp(k, "en") == 0 && rw_ctrl_parse_i32(v, &iv) && rw_gs_valid_game_pace(iv)) {
		d->game_pace_en = iv;
		d->game_pace_valid = true;
	} else if (strcmp(k, "band") == 0 && rw_ctrl_parse_i32(v, &iv) && iv >= 0 && iv <= 240) {
		d->game_pace_band = iv;
		d->game_pace_valid = true;
	} else if (strcmp(k, "cap_mhz") == 0 && rw_ctrl_parse_i32(v, &iv) && iv >= 0 && iv <= 2000) {
		d->game_pace_cap_mhz = iv;
		d->game_pace_valid = true;
	} else if (strcmp(k, "ddr_saved") == 0 && v[0] >= '0' && v[0] <= '9') {
		char *endp = NULL;
		unsigned long long u = strtoull(v, &endp, 10);
		if (endp != v && endp != NULL && *endp == '\0') {
			d->game_pace_ddr_saved = (uint64_t)u;
			d->game_pace_valid = true;
		}
	}
}

static inline bool
rw_gs_parse_game_pace_w73_stats(const char *s, rw_gs_dock_telem_t *d)
{
	if (s == NULL || d == NULL) return false;
	d->game_pace_valid = false;
	rw_ctrl_iter_kv(s, rw_gs_game_pace_w73_cb, d);
	return d->game_pace_valid;
}

/* ---- W38 AW96205 Dual Shoulder Triggers Telemetry & Mapping Math ------------------------------ */

static inline bool
rw_gs_trig_parse_sub_kv_int(const char *start, const char *end, const char *key, int *out)
{
	size_t klen = strlen(key);
	const char *p = start;

	while (p < end && (size_t)(end - p) > klen) {
		if ((p == start || p[-1] == '(' || p[-1] == ',') &&
		    strncmp(p, key, klen) == 0 && p[klen] == '=') {
			const char *v = p + klen + 1;
			char tmp[32];
			size_t n = 0u;
			while (v + n < end && v[n] != ',' && v[n] != ')' && n + 1u < sizeof(tmp)) {
				tmp[n] = v[n];
				n++;
			}
			tmp[n] = '\0';
			int32_t parsed = 0;
			if (rw_ctrl_parse_i32(tmp, &parsed)) {
				*out = (int)parsed;
				return true;
			}
			return false;
		}
		p++;
	}
	return false;
}

static inline void
rw_gs_trig_parse_sar_blob(const char *v, int *ok_out, uint32_t *pr_out, int *diff_out)
{
	const char *lp = strchr(v, '(');
	const char *rp = (lp != NULL) ? strchr(lp, ')') : NULL;
	int tmp = 0;

	if (lp == NULL || rp == NULL || rp <= lp) return;
	if (rw_gs_trig_parse_sub_kv_int(lp + 1, rp, "ok", &tmp)) {
		*ok_out = tmp ? 1 : 0;
	}
	if (rw_gs_trig_parse_sub_kv_int(lp + 1, rp, "pr", &tmp) && tmp >= 0) {
		*pr_out = (uint32_t)tmp;
	}
	if (rw_gs_trig_parse_sub_kv_int(lp + 1, rp, "diff", &tmp)) {
		*diff_out = tmp;
	}
}

static inline bool
rw_gs_trig_parse_map_str(const char *v, uint32_t *lx, uint32_t *ly, uint32_t *rx, uint32_t *ry)
{
	unsigned long vals[4] = {0, 0, 0, 0};
	const char *p = v;

	if (v == NULL || lx == NULL || ly == NULL || rx == NULL || ry == NULL) return false;
	for (int i = 0; i < 4; i++) {
		char *end = NULL;
		if (*p < '0' || *p > '9') return false;
		vals[i] = strtoul(p, &end, 10);
		if (end == p) return false;
		if (i < 3) {
			if (*end != ',') return false;
			p = end + 1;
		} else {
			if (*end != '\0') return false;
		}
	}
	if (vals[0] >= RW_GS_TRIG_FB_W) vals[0] = RW_GS_TRIG_FB_W - 1u;
	if (vals[1] >= RW_GS_TRIG_FB_H) vals[1] = RW_GS_TRIG_FB_H - 1u;
	if (vals[2] >= RW_GS_TRIG_FB_W) vals[2] = RW_GS_TRIG_FB_W - 1u;
	if (vals[3] >= RW_GS_TRIG_FB_H) vals[3] = RW_GS_TRIG_FB_H - 1u;
	*lx = (uint32_t)vals[0];
	*ly = (uint32_t)vals[1];
	*rx = (uint32_t)vals[2];
	*ry = (uint32_t)vals[3];
	return true;
}

static inline void
rw_gs_triggers_cb(const char *k, const char *v, void *ctx)
{
	rw_gs_dock_telem_t *d = (rw_gs_dock_telem_t *)ctx;
	int32_t iv = 0;

	if (strcmp(k, "ready") == 0 && rw_ctrl_parse_i32(v, &iv)) {
		d->trig_ready = iv ? 1 : 0;
		d->trig_valid = true;
	} else if (strcmp(k, "en") == 0 && rw_ctrl_parse_i32(v, &iv)) {
		d->trig_en = iv ? 1 : 0;
	} else if (strcmp(k, "mode") == 0 && rw_ctrl_parse_i32(v, &iv)) {
		d->trig_mode = (int)iv;
	} else if (strcmp(k, "sar0") == 0) {
		rw_gs_trig_parse_sar_blob(v, &d->trig_sar0_ok, &d->trig_l_pr, &d->trig_l_diff);
		d->trig_valid = true;
	} else if (strcmp(k, "sar1") == 0) {
		rw_gs_trig_parse_sar_blob(v, &d->trig_sar1_ok, &d->trig_r_pr, &d->trig_r_diff);
		d->trig_valid = true;
	} else if (strcmp(k, "map") == 0) {
		(void)rw_gs_trig_parse_map_str(v, &d->trig_lx, &d->trig_ly, &d->trig_rx, &d->trig_ry);
	} else if (strcmp(k, "aot") == 0 && rw_ctrl_parse_i32(v, &iv) && iv >= 0) {
		d->trig_aot = (uint32_t)iv;
	}
}

static inline bool
rw_gs_parse_triggers_stats(const char *s, rw_gs_dock_telem_t *d)
{
	if (s == NULL || d == NULL) return false;
	d->trig_valid = false;
	rw_ctrl_iter_kv(s, rw_gs_triggers_cb, d);
	return d->trig_valid;
}

/*
 * Standard RedMagic landscape orientation:
 *   - Earpiece on LEFT (u = 0.0 -> py = 0)
 *   - USB-C on RIGHT   (u = 1.0 -> py = 2687)
 *   - Triggers on TOP  (v = 0.0 -> px = 1215)
 *   - Bottom edge      (v = 1.0 -> px = 0)
 */
static inline void
rw_gs_trig_px_to_land(uint32_t px, uint32_t py, double *out_u, double *out_v)
{
	double cx = (px >= RW_GS_TRIG_FB_W) ? (double)(RW_GS_TRIG_FB_W - 1u) : (double)px;
	double cy = (py >= RW_GS_TRIG_FB_H) ? (double)(RW_GS_TRIG_FB_H - 1u) : (double)py;
	if (out_u != NULL) *out_u = cy / (double)(RW_GS_TRIG_FB_H - 1u);
	if (out_v != NULL) *out_v = 1.0 - (cx / (double)(RW_GS_TRIG_FB_W - 1u));
}

static inline void
rw_gs_trig_land_to_px(double u, double v, uint32_t *out_px, uint32_t *out_py)
{
	if (!rw_gs_is_finite(u)) u = 0.5;
	if (!rw_gs_is_finite(v)) v = 0.5;
	if (u < 0.0) u = 0.0;
	if (u > 1.0) u = 1.0;
	if (v < 0.0) v = 0.0;
	if (v > 1.0) v = 1.0;
	uint32_t px = (uint32_t)((1.0 - v) * (double)(RW_GS_TRIG_FB_W - 1u) + 0.5);
	uint32_t py = (uint32_t)(u * (double)(RW_GS_TRIG_FB_H - 1u) + 0.5);
	if (px >= RW_GS_TRIG_FB_W) px = RW_GS_TRIG_FB_W - 1u;
	if (py >= RW_GS_TRIG_FB_H) py = RW_GS_TRIG_FB_H - 1u;
	if (out_px != NULL) *out_px = px;
	if (out_py != NULL) *out_py = py;
}

static inline void
rw_gs_trig_preset_coords(int preset, uint32_t *lx, uint32_t *ly, uint32_t *rx, uint32_t *ry)
{
	uint32_t a, b, c, d;
	switch (preset) {
	case 1: /* FPS ADS / Fire (upper-left / upper-right) */
		a = 950u; b = 480u; c = 950u; d = 2210u;
		break;
	case 2: /* MOBA Skill / Attack */
		a = 360u; b = 420u; c = 310u; d = 2280u;
		break;
	case 0:
	default: /* Default bottom thumb zones */
		a = RW_GS_TRIG_DEF_LX; b = RW_GS_TRIG_DEF_LY;
		c = RW_GS_TRIG_DEF_RX; d = RW_GS_TRIG_DEF_RY;
		break;
	}
	if (lx != NULL) *lx = a;
	if (ly != NULL) *ly = b;
	if (rx != NULL) *rx = c;
	if (ry != NULL) *ry = d;
}

/* ---- Physical Red Switch State Machine -------------------------------------------------------- */

static inline void
rw_gs_switch_state_init(rw_gs_sw_state_t *st)
{
	if (st == NULL) return;
	memset(st, 0, sizeof(*st));
}

/*
 * Unpack packed uint64_t event word shared by both:
 *   - hw.nx789j_gamespace_switch
 *   - hw.nx789j_slider_event (w27_full)
 * Format: (seq << 8) | flags
 *   bit 0: active / eff_muted (1=ON/GAMESPACE/SILENT, 0=OFF/RING)
 *   bit 1: usable
 *   bit 2: ios_haptic
 *   bit 3: simulated
 *   bit 4: initialized
 *   bit 5: panel_dark
 */
static inline void
rw_gs_unpack_slider_event(
    uint64_t word,
    uint64_t *seq_out,
    bool *on_out,
    bool *usable_out,
    bool *initialized_out,
    bool *panel_dark_out,
    bool *simulated_out)
{
	if (seq_out != NULL)         *seq_out         = (word >> 8);
	if (on_out != NULL)          *on_out          = (word & (1ULL << 0)) != 0ULL;
	if (usable_out != NULL)      *usable_out      = (word & (1ULL << 1)) != 0ULL;
	if (simulated_out != NULL)   *simulated_out   = (word & (1ULL << 3)) != 0ULL;
	if (initialized_out != NULL) *initialized_out = (word & (1ULL << 4)) != 0ULL;
	if (panel_dark_out != NULL)  *panel_dark_out  = (word & (1ULL << 5)) != 0ULL;
}

static inline rw_gs_sw_action_t
rw_gs_switch_step(rw_gs_sw_state_t *st, uint64_t event_word, int slider_mode, bool disabled)
{
	uint64_t seq = 0;
	bool on = false;

	if (st == NULL) {
		return RW_GS_SW_NONE;
	}
	rw_gs_unpack_slider_event(event_word, &seq, &on, NULL, NULL, NULL, NULL);

	/* Silent boot: never fire on initial latch or when seq == 0. */
	if (!st->initialized || seq == 0ULL) {
		st->initialized = true;
		st->last_seq = seq;
		st->last_on = on ? 1 : 0;
		return RW_GS_SW_NONE;
	}
	if (seq == st->last_seq) {
		return RW_GS_SW_NONE;
	}

	st->last_seq = seq;
	st->last_on = on ? 1 : 0;

	if (disabled || slider_mode != RW_SLIDER_MODE_GAMESPACE) {
		if (!on && st->in_lobby) {
			st->in_lobby = false;
			return RW_GS_SW_EXIT;
		}
		return RW_GS_SW_NONE;
	}

	if (on) {
		if (!st->in_lobby) {
			st->in_lobby = true;
			return RW_GS_SW_ENTER;
		}
		return RW_GS_SW_NONE;
	}
	if (st->in_lobby) {
		st->in_lobby = false;
		return RW_GS_SW_EXIT;
	}
	return RW_GS_SW_NONE;
}

#ifdef __cplusplus
}
#endif

#endif /* RW_GAMESPACE_CORE_H */
