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
#define RW_NOTIFY_GAMESPACE            "com.redwood.gamespace.configChanged"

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
	int  fs_mode;      /* 0=stock, 1=landscape keep bottom, 2=full all */
	int  fs_margin_pt; /* 0..24 pt */
} rw_gs_game_t;

typedef struct {
	int          enabled;      /* 0/1 master switch */
	int          auto_restore; /* 0/1 restore daily cfg on exit/lock/screen off */
	size_t       count;
	rw_gs_game_t games[RW_GS_MAX_GAMES];
} rw_gs_cfg_t;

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
	    "auto_restore=%d\n",
	    cfg->enabled ? 1 : 0,
	    cfg->auto_restore ? 1 : 0);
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
		int w = snprintf(buf + off, sz - (size_t)off,
		    "game=%s|%s|%d|%d|%d|%d|%d|%d|%d\n",
		    g.bundle_id, g.display_name,
		    g.enabled, g.perf_mode, g.fan_policy, g.fan_duty,
		    g.rgb_mode, g.fs_mode, g.fs_margin_pt);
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
	const char *fields[9];
	size_t flens[9];
	const char *p = val;
	char tmp[RW_GS_BID_MAX];
	int iv;

	if (val == NULL || out == NULL) {
		return false;
	}
	for (int f = 0; f < 9; f++) {
		fields[f] = p;
		if (f < 8) {
			const char *bar = strchr(p, '|');
			if (bar == NULL) {
				return false;
			}
			flens[f] = (size_t)(bar - p);
			p = bar + 1;
		} else {
			flens[f] = strlen(p);
		}
	}
	if (flens[0] == 0u || flens[0] >= RW_GS_BID_MAX || flens[1] >= RW_GS_NAME_MAX) {
		return false;
	}
	memset(out, 0, sizeof(*out));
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

#ifdef __cplusplus
}
#endif

#endif /* RW_GAMESPACE_CORE_H */
