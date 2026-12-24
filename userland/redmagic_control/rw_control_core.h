/*
 * rw_control_core.h -- Shared pure-C configuration model, scene联动 preset engine,
 * persistence parser/formatter, boot-safe resolver, and live telemetry parsers for
 * NX789J (RedMagic 10 Pro) RedMagicControl.app + rw-gamectl.
 *
 * ZERO Objective-C / UIKit / PrivateFrameworks dependencies.
 * Tested on host with clang -Wall -Wextra -Werror -fsanitize=address,leak,undefined.
 */
#ifndef RW_CONTROL_CORE_H
#define RW_CONTROL_CORE_H

#include <limits.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifdef __cplusplus
extern "C" {
#endif

#define RW_CONTROL_CONF_DIR          "/private/var/hakios"
#define RW_CONTROL_CONF_PATH         "/private/var/hakios/redmagic_control.conf"
#define RW_CONTROL_DISABLE_SENTINEL  "/var/jb/.redmagic_control_disabled"
#define RW_LOWPOWER_ACTIVE_PATH      "/private/var/hakios/lowpower.active"

#define RW_NOTIFY_PERF               "com.redwood.ccperf.stateChanged"
#define RW_NOTIFY_FAN                "com.redwood.ccfan.stateChanged"
#define RW_NOTIFY_RGB                "com.redwood.ccrgb.stateChanged"
#define RW_NOTIFY_GAMECTL            "com.redwood.gamectl.stateChanged"

#define RW_FAN_DUTY_MIN_RUN          35
#define RW_FAN_DUTY_MAX              100
#define RW_RGB_DEFAULT_COLOR         0xF00020u
#define RW_RGB_DEFAULT_BRIGHT        200
#define RW_RGB_ZONE_ALL              7
#define RW_RGB_IMAX_DEFAULT          9
#define RW_RGB_IMAX_MAX              12

typedef enum {
	RW_PERF_ECO      = 0, /* 省电 (Eco) */
	RW_PERF_BALANCED = 1, /* 均衡 (Balance, default) */
	RW_PERF_RISE     = 2, /* 觉醒 (Rise) */
	RW_PERF_DIABLO   = 3, /* 破坏神 (Diablo) */
} rw_perf_mode_t;

typedef enum {
	RW_FAN_POLICY_OFF    = 0, /* auto=0, duty=0 */
	RW_FAN_POLICY_QUIET  = 1, /* auto=1, duty=0 */
	RW_FAN_POLICY_AUTO   = 2, /* auto=2, duty=0 */
	RW_FAN_POLICY_MANUAL = 3, /* auto=0, duty=35..100 */
} rw_fan_policy_t;

typedef struct {
	int      perf_mode;        /* 0..3 (rw_perf_mode_t) */
	int      link_fan;         /* 0/1: scene switches auto-adjust fan */
	int      link_rgb;         /* 0/1: scene switches auto-adjust RGB */
	int      diablo_fan_max;   /* 0=smart auto(2), 1=manual 100% in Diablo */
	int      fan_policy;       /* 0..3 (rw_fan_policy_t) */
	int      fan_manual_duty;  /* 35..100 */
	int      rgb_mode;         /* 0..5 */
	uint32_t rgb_color;        /* 0x000000..0xFFFFFF */
	int      rgb_bright;       /* 0..255 */
	int      rgb_zones;        /* bitmask 0..7 (1=trig,2=fan,4=logo) */
	int      rgb_imax;         /* 0..12 (default 9=40mA) */
	int      boot_restore;     /* 0/1: restore config at cold boot */
	int      boot_safe_perf;   /* 0/1: Diablo falls back to Balanced at cold boot */
} rw_control_cfg_t;

typedef struct {
	bool     cpu_valid;
	int      cpu_profile;
	int      perf_cur_khz;
	int      perf_max_khz;
	int      prime_cur_khz;
	int      prime_max_khz;
	int      busy0_pct;
	int      busy1_pct;
	int      soc_dc;
	int      gpu_dc;
	int      batt_dc;
	int      prime_bias;
	int      gov_eff;
	int      gpu_bright_slumber;

	bool     gpu_valid;
	int      gpu_cur_mhz;
	int      gpu_min_mhz;
	int      gpu_max_mhz;
	int      gpu_cap_mhz;
	int      gpu_lock_mhz;

	bool     fan_valid;
	bool     fan_ready;
	bool     fan_broken;
	bool     fan_running;
	bool     fan_dark_pause;
	bool     fan_stalled;
	bool     fan_degraded;
	bool     fan_chgr;
	bool     fan_lowbatt;
	int      fan_duty;
	int      fan_want;
	int      fan_target;
	int      fan_auto;
	int      fan_auto_duty;
	uint32_t fan_rpm;
	int      fan_batt_dc;
	int      fan_soc_dc;
	int      fan_batt_soc;
	uint32_t fan_spin_min;

	bool     rgb_valid;
	bool     rgb_ready;
	bool     rgb_broken;
	bool     rgb_active;
	bool     rgb_dark_pause;
	int      rgb_chip;
	int      rgb_rev;
	int      rgb_mode;
	uint32_t rgb_color;
	int      rgb_bright;
	int      rgb_zones;
	int      rgb_imax;
	uint32_t rgb_errs;
} rw_control_telem_t;

static inline int
rw_ctrl_clamp_int(int v, int lo, int hi)
{
	if (v < lo) return lo;
	if (v > hi) return hi;
	return v;
}

static inline void
rw_control_cfg_defaults(rw_control_cfg_t *cfg)
{
	if (cfg == NULL) return;
	memset(cfg, 0, sizeof(*cfg));
	cfg->perf_mode       = RW_PERF_BALANCED;
	cfg->link_fan        = 1;
	cfg->link_rgb        = 1;
	cfg->diablo_fan_max  = 0;
	cfg->fan_policy      = RW_FAN_POLICY_OFF;
	cfg->fan_manual_duty = 75;
	cfg->rgb_mode        = 0;
	cfg->rgb_color       = RW_RGB_DEFAULT_COLOR;
	cfg->rgb_bright      = RW_RGB_DEFAULT_BRIGHT;
	cfg->rgb_zones       = RW_RGB_ZONE_ALL;
	cfg->rgb_imax        = RW_RGB_IMAX_DEFAULT;
	cfg->boot_restore    = 1;
	cfg->boot_safe_perf  = 1;
}

static inline void
rw_control_cfg_clamp(rw_control_cfg_t *cfg)
{
	if (cfg == NULL) return;
	cfg->perf_mode       = rw_ctrl_clamp_int(cfg->perf_mode, RW_PERF_ECO, RW_PERF_DIABLO);
	cfg->link_fan        = cfg->link_fan ? 1 : 0;
	cfg->link_rgb        = cfg->link_rgb ? 1 : 0;
	cfg->diablo_fan_max  = cfg->diablo_fan_max ? 1 : 0;
	cfg->fan_policy      = rw_ctrl_clamp_int(cfg->fan_policy, RW_FAN_POLICY_OFF, RW_FAN_POLICY_MANUAL);
	cfg->fan_manual_duty = rw_ctrl_clamp_int(cfg->fan_manual_duty, RW_FAN_DUTY_MIN_RUN, RW_FAN_DUTY_MAX);
	cfg->rgb_mode        = rw_ctrl_clamp_int(cfg->rgb_mode, 0, 5);
	cfg->rgb_color       = cfg->rgb_color & 0x00FFFFFFu;
	cfg->rgb_bright      = rw_ctrl_clamp_int(cfg->rgb_bright, 0, 255);
	cfg->rgb_zones       = rw_ctrl_clamp_int(cfg->rgb_zones, 0, RW_RGB_ZONE_ALL);
	cfg->rgb_imax        = rw_ctrl_clamp_int(cfg->rgb_imax, 0, RW_RGB_IMAX_MAX);
	cfg->boot_restore    = cfg->boot_restore ? 1 : 0;
	cfg->boot_safe_perf  = cfg->boot_safe_perf ? 1 : 0;
}

static inline const char *
rw_control_scene_cli_name(rw_perf_mode_t mode)
{
	switch (mode) {
	case RW_PERF_ECO:      return "eco";
	case RW_PERF_BALANCED: return "balanced";
	case RW_PERF_RISE:     return "rise";
	case RW_PERF_DIABLO:   return "diablo";
	default:               return NULL;
	}
}

static inline bool
rw_control_parse_scene(const char *s, rw_perf_mode_t *out)
{
	if (s == NULL || out == NULL) return false;
	if (strcmp(s, "eco") == 0) { *out = RW_PERF_ECO; return true; }
	if (strcmp(s, "balanced") == 0 || strcmp(s, "balance") == 0) {
		*out = RW_PERF_BALANCED;
		return true;
	}
	if (strcmp(s, "rise") == 0 || strcmp(s, "gaming") == 0) {
		*out = RW_PERF_RISE;
		return true;
	}
	if (strcmp(s, "diablo") == 0 || strcmp(s, "beyond") == 0 || strcmp(s, "turbo") == 0) {
		*out = RW_PERF_DIABLO;
		return true;
	}
	return false;
}

static inline const char *
rw_control_fan_policy_cli_name(rw_fan_policy_t pol)
{
	switch (pol) {
	case RW_FAN_POLICY_OFF:    return "off";
	case RW_FAN_POLICY_QUIET:  return "quiet";
	case RW_FAN_POLICY_AUTO:   return "auto";
	case RW_FAN_POLICY_MANUAL: return "manual";
	default:                   return NULL;
	}
}

static inline void
rw_control_scene_profile_params(rw_perf_mode_t mode, bool in_game,
    int *cpu_profile, int *prime_bias, int *gpu_min_mhz,
    int *gov_eff, int *gpu_bright_slumber,
    int *perf_max_khz, int *prime_max_khz,
    int *gpu_max_mhz, int *prime_turbo, int *ddr_peak_ib)
{
	switch (mode) {
	case RW_PERF_ECO:
		if (cpu_profile)        *cpu_profile        = 1;
		if (prime_bias)         *prime_bias         = 0;
		if (gpu_min_mhz)        *gpu_min_mhz        = 0;
		if (gov_eff)            *gov_eff            = 2;
		if (gpu_bright_slumber) *gpu_bright_slumber = 2;
		if (perf_max_khz)       *perf_max_khz       = 2016000; /* 2.02 GHz Perf cap */
		if (prime_max_khz)      *prime_max_khz      = 1958400; /* 1.96 GHz Prime cap */
		if (gpu_max_mhz)        *gpu_max_mhz        = 570;
		if (prime_turbo)        *prime_turbo        = 0;
		if (ddr_peak_ib)        *ddr_peak_ib        = 0x2000;
		break;
	case RW_PERF_BALANCED:
		if (cpu_profile)        *cpu_profile        = 1;
		if (prime_bias)         *prime_bias         = 1;
		if (gpu_min_mhz)        *gpu_min_mhz        = 0;
		if (gov_eff)            *gov_eff            = 1;
		if (gpu_bright_slumber) *gpu_bright_slumber = 2;
		if (in_game) {
			/* In-game sustained thermal envelope (~54C in smoba). */
			if (perf_max_khz)   *perf_max_khz       = 2400000; /* 2.40 GHz Perf cap */
			if (prime_max_khz)  *prime_max_khz      = 2649600; /* 2.65 GHz Prime cap */
			if (gpu_max_mhz)    *gpu_max_mhz        = 660;
			if (prime_turbo)    *prime_turbo        = 0;
			if (ddr_peak_ib)    *ddr_peak_ib        = 0x2000;
		} else {
			/* Daily desktop uncapped burst headroom (Dec 20 v2.2 smooth baseline). */
			if (perf_max_khz)   *perf_max_khz       = 0;
			if (prime_max_khz)  *prime_max_khz      = 0;
			if (gpu_max_mhz)    *gpu_max_mhz        = 0;
			if (prime_turbo)    *prime_turbo        = 1;
			if (ddr_peak_ib)    *ddr_peak_ib        = 0x3fff;
		}
		break;
	case RW_PERF_RISE:
		if (cpu_profile)        *cpu_profile        = 1;
		if (gpu_min_mhz)        *gpu_min_mhz        = 0;
		if (gpu_bright_slumber) *gpu_bright_slumber = 2;
		if (in_game) {
			/* In-game sustained Rise ceiling. */
			if (prime_bias)     *prime_bias         = 1;
			if (gov_eff)        *gov_eff            = 1;
			if (perf_max_khz)   *perf_max_khz       = 3072000; /* 3.07 GHz Perf cap */
			if (prime_max_khz)  *prime_max_khz      = 3513600; /* 3.51 GHz Prime cap */
			if (gpu_max_mhz)    *gpu_max_mhz        = 832;
			if (prime_turbo)    *prime_turbo        = 0;
			if (ddr_peak_ib)    *ddr_peak_ib        = 0x2000;
		} else {
			/* Daily high-smoothness responsive profile. */
			if (prime_bias)     *prime_bias         = 2;
			if (gov_eff)        *gov_eff            = 0;
			if (perf_max_khz)   *perf_max_khz       = 0;
			if (prime_max_khz)  *prime_max_khz      = 0;
			if (gpu_max_mhz)    *gpu_max_mhz        = 0;
			if (prime_turbo)    *prime_turbo        = 1;
			if (ddr_peak_ib)    *ddr_peak_ib        = 0x3fff;
		}
		break;
	case RW_PERF_DIABLO:
	default:
		if (cpu_profile)        *cpu_profile        = 2;
		if (prime_bias)         *prime_bias         = 2;
		if (gpu_min_mhz)        *gpu_min_mhz        = 734;
		if (gov_eff)            *gov_eff            = 0;
		if (gpu_bright_slumber) *gpu_bright_slumber = 0;
		if (perf_max_khz)       *perf_max_khz       = 0; /* 0 = follow profile default (3.53/4.32 GHz) */
		if (prime_max_khz)      *prime_max_khz      = 0;
		if (gpu_max_mhz)        *gpu_max_mhz        = 0; /* full 1100 MHz */
		if (prime_turbo)        *prime_turbo        = 1;
		if (ddr_peak_ib)        *ddr_peak_ib        = 0x3fff;
		break;
	}
}

static inline void
rw_control_scene_hw_params(rw_perf_mode_t mode, int *cpu_profile, int *prime_bias, int *gpu_min_mhz)
{
	rw_control_scene_profile_params(mode, false,
	    cpu_profile, prime_bias, gpu_min_mhz,
	    NULL, NULL, NULL, NULL, NULL, NULL, NULL);
}

static inline void
rw_control_scene_gov_params(rw_perf_mode_t mode, int *gov_eff, int *gpu_bright_slumber)
{
	rw_control_scene_profile_params(mode, false,
	    NULL, NULL, NULL,
	    gov_eff, gpu_bright_slumber,
	    NULL, NULL, NULL, NULL, NULL);
}

static inline void
rw_control_scene_cpu_caps(rw_perf_mode_t mode, int *perf_max_khz, int *prime_max_khz)
{
	rw_control_scene_profile_params(mode, false,
	    NULL, NULL, NULL,
	    NULL, NULL,
	    perf_max_khz, prime_max_khz,
	    NULL, NULL, NULL);
}

static inline void
rw_control_scene_power_caps(rw_perf_mode_t mode, int *gpu_max_mhz, int *prime_turbo, int *ddr_peak_ib)
{
	rw_control_scene_profile_params(mode, false,
	    NULL, NULL, NULL,
	    NULL, NULL,
	    NULL, NULL,
	    gpu_max_mhz, prime_turbo, ddr_peak_ib);
}

/*
 * Smart scene auto-linking (A2):
 *   eco      -> fan off, rgb off
 *   balanced -> fan off, rgb off
 *   rise     -> fan auto(2), rgb gaming(4)
 *   diablo   -> fan (diablo_fan_max ? manual 100% : auto(2)), rgb gaming(4) with bright >= 220
 */
static inline void
rw_control_apply_scene_preset(rw_control_cfg_t *cfg, rw_perf_mode_t mode)
{
	if (cfg == NULL) return;
	rw_control_cfg_clamp(cfg);
	cfg->perf_mode = rw_ctrl_clamp_int((int)mode, RW_PERF_ECO, RW_PERF_DIABLO);

	switch ((rw_perf_mode_t)cfg->perf_mode) {
	case RW_PERF_ECO:
		if (cfg->link_fan) {
			cfg->fan_policy = RW_FAN_POLICY_OFF;
		}
		if (cfg->link_rgb) {
			cfg->rgb_mode = 0;
		}
		break;
	case RW_PERF_BALANCED:
		if (cfg->link_fan) {
			cfg->fan_policy = RW_FAN_POLICY_OFF;
		}
		if (cfg->link_rgb) {
			cfg->rgb_mode = 0;
		}
		break;
	case RW_PERF_RISE:
		if (cfg->link_fan) {
			cfg->fan_policy = RW_FAN_POLICY_AUTO;
		}
		if (cfg->link_rgb) {
			cfg->rgb_mode = 4; /* gaming */
		}
		break;
	case RW_PERF_DIABLO:
		if (cfg->link_fan) {
			if (cfg->diablo_fan_max) {
				cfg->fan_policy = RW_FAN_POLICY_MANUAL;
				cfg->fan_manual_duty = 100;
			} else {
				cfg->fan_policy = RW_FAN_POLICY_AUTO;
			}
		}
		if (cfg->link_rgb) {
			cfg->rgb_mode = 4; /* gaming */
			if (cfg->rgb_bright < 220) {
				cfg->rgb_bright = 220;
			}
		}
		break;
	}
	rw_control_cfg_clamp(cfg);
}

/*
 * Cold-boot restore policy (A3):
 *   - If !boot_restore, do not touch hardware.
 *   - If boot_safe_perf && perf_mode == DIABLO, fall back to BALANCED and
 *     soften Diablo-forced 100% manual fan down to smart auto(2).
 *   - Preserves saved RGB preferences and non-Diablo fan modes.
 */
static inline void
rw_control_resolve_boot_cfg(const rw_control_cfg_t *saved, rw_control_cfg_t *out, bool *should_apply)
{
	rw_control_cfg_t tmp;

	if (out == NULL || should_apply == NULL) return;
	if (saved == NULL) {
		rw_control_cfg_defaults(out);
		*should_apply = false;
		return;
	}
	tmp = *saved;
	rw_control_cfg_clamp(&tmp);
	if (!tmp.boot_restore) {
		*out = tmp;
		*should_apply = false;
		return;
	}
	if (tmp.boot_safe_perf && tmp.perf_mode == RW_PERF_DIABLO) {
		tmp.perf_mode = RW_PERF_BALANCED;
		if (tmp.fan_policy == RW_FAN_POLICY_MANUAL && tmp.fan_manual_duty >= 95 && tmp.diablo_fan_max) {
			tmp.fan_policy = RW_FAN_POLICY_AUTO;
		}
	}
	*out = tmp;
	*should_apply = true;
}

static inline bool
rw_ctrl_parse_i32(const char *s, int *out)
{
	char *endp = NULL;
	long v;
	if (s == NULL || *s == '\0' || out == NULL) return false;
	if (*s == ' ' || *s == '\t' || *s == '+') return false;
	v = strtol(s, &endp, 10);
	if (endp == s || *endp != '\0' || v < INT_MIN || v > INT_MAX) return false;
	*out = (int)v;
	return true;
}

static inline bool
rw_ctrl_parse_u32(const char *s, uint32_t *out)
{
	char *endp = NULL;
	unsigned long v;
	if (s == NULL || *s == '\0' || out == NULL) return false;
	if (*s < '0' || *s > '9') return false;
	v = strtoul(s, &endp, 10);
	if (endp == s || *endp != '\0' || v > UINT32_MAX) return false;
	*out = (uint32_t)v;
	return true;
}

static inline bool
rw_ctrl_parse_hex_u32(const char *s, uint32_t *out)
{
	char *endp = NULL;
	unsigned long v;
	if (s == NULL || *s == '\0' || out == NULL) return false;
	if (s[0] == '0' && (s[1] == 'x' || s[1] == 'X')) s += 2;
	if (*s == '\0') return false;
	for (const char *q = s; *q != '\0'; q++) {
		char c = *q;
		bool ok = (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F');
		if (!ok) return false;
	}
	v = strtoul(s, &endp, 16);
	if (endp == s || *endp != '\0' || v > UINT32_MAX) return false;
	*out = (uint32_t)v;
	return true;
}

static inline bool
rw_ctrl_parse_pair_i32(const char *s, int *a, int *b)
{
	const char *slash;
	char buf[32];
	size_t n;
	if (s == NULL || a == NULL || b == NULL) return false;
	slash = strchr(s, '/');
	if (slash == NULL) return false;
	n = (size_t)(slash - s);
	if (n == 0 || n >= sizeof(buf)) return false;
	memcpy(buf, s, n);
	buf[n] = '\0';
	return rw_ctrl_parse_i32(buf, a) && rw_ctrl_parse_i32(slash + 1, b);
}

static inline int
rw_control_cfg_format(const rw_control_cfg_t *cfg_in, char *buf, size_t sz)
{
	rw_control_cfg_t c;
	if (cfg_in == NULL || buf == NULL || sz == 0) return -1;
	c = *cfg_in;
	rw_control_cfg_clamp(&c);
	return snprintf(buf, sz,
	    "# NX789J RedMagicControl configuration\n"
	    "perf_mode=%d\n"
	    "link_fan=%d\n"
	    "link_rgb=%d\n"
	    "diablo_fan_max=%d\n"
	    "fan_policy=%d\n"
	    "fan_manual_duty=%d\n"
	    "rgb_mode=%d\n"
	    "rgb_color=0x%06x\n"
	    "rgb_bright=%d\n"
	    "rgb_zones=%d\n"
	    "rgb_imax=%d\n"
	    "boot_restore=%d\n"
	    "boot_safe_perf=%d\n",
	    c.perf_mode, c.link_fan, c.link_rgb, c.diablo_fan_max,
	    c.fan_policy, c.fan_manual_duty,
	    c.rgb_mode, (unsigned)c.rgb_color, c.rgb_bright, c.rgb_zones, c.rgb_imax,
	    c.boot_restore, c.boot_safe_perf);
}

static inline bool
rw_control_cfg_parse(const char *text, rw_control_cfg_t *cfg)
{
	const char *p;
	int matched = 0;

	if (cfg == NULL) return false;
	rw_control_cfg_defaults(cfg);
	if (text == NULL || text[0] == '\0') return false;

	p = text;
	while (*p != '\0') {
		char key[32];
		char val[64];
		const char *line_start, *line_end, *eq;
		size_t klen, vlen;
		int iv;
		uint32_t uv;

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

		if (strcmp(key, "perf_mode") == 0 && rw_ctrl_parse_i32(val, &iv)) {
			cfg->perf_mode = iv; matched++;
		} else if (strcmp(key, "link_fan") == 0 && rw_ctrl_parse_i32(val, &iv)) {
			cfg->link_fan = iv ? 1 : 0; matched++;
		} else if (strcmp(key, "link_rgb") == 0 && rw_ctrl_parse_i32(val, &iv)) {
			cfg->link_rgb = iv ? 1 : 0; matched++;
		} else if (strcmp(key, "diablo_fan_max") == 0 && rw_ctrl_parse_i32(val, &iv)) {
			cfg->diablo_fan_max = iv ? 1 : 0; matched++;
		} else if (strcmp(key, "fan_policy") == 0 && rw_ctrl_parse_i32(val, &iv)) {
			cfg->fan_policy = iv; matched++;
		} else if (strcmp(key, "fan_manual_duty") == 0 && rw_ctrl_parse_i32(val, &iv)) {
			cfg->fan_manual_duty = iv; matched++;
		} else if (strcmp(key, "rgb_mode") == 0 && rw_ctrl_parse_i32(val, &iv)) {
			cfg->rgb_mode = iv; matched++;
		} else if (strcmp(key, "rgb_color") == 0 && rw_ctrl_parse_hex_u32(val, &uv)) {
			cfg->rgb_color = uv & 0x00FFFFFFu; matched++;
		} else if (strcmp(key, "rgb_bright") == 0 && rw_ctrl_parse_i32(val, &iv)) {
			cfg->rgb_bright = iv; matched++;
		} else if (strcmp(key, "rgb_zones") == 0 && rw_ctrl_parse_i32(val, &iv)) {
			cfg->rgb_zones = iv; matched++;
		} else if (strcmp(key, "rgb_imax") == 0 && rw_ctrl_parse_i32(val, &iv)) {
			cfg->rgb_imax = iv; matched++;
		} else if (strcmp(key, "boot_restore") == 0 && rw_ctrl_parse_i32(val, &iv)) {
			cfg->boot_restore = iv ? 1 : 0; matched++;
		} else if (strcmp(key, "boot_safe_perf") == 0 && rw_ctrl_parse_i32(val, &iv)) {
			cfg->boot_safe_perf = iv ? 1 : 0; matched++;
		}
	}
	rw_control_cfg_clamp(cfg);
	return matched > 0;
}

static inline void
rw_ctrl_iter_kv(const char *s, void (*cb)(const char *k, const char *v, void *ctx), void *ctx)
{
	const char *p = s;
	if (s == NULL || cb == NULL) return;
	while (*p != '\0') {
		char key[32];
		char val[64];
		const char *ts, *te, *eq;
		size_t klen, vlen;

		while (*p == ' ' || *p == '\t' || *p == '\r' || *p == '\n') p++;
		if (*p == '\0') break;
		ts = p;
		while (*p != '\0' && *p != ' ' && *p != '\t' && *p != '\r' && *p != '\n') p++;
		te = p;
		eq = (const char *)memchr(ts, '=', (size_t)(te - ts));
		if (eq == NULL || eq == ts || eq + 1 >= te) continue;
		klen = (size_t)(eq - ts);
		vlen = (size_t)(te - (eq + 1));
		if (klen >= sizeof(key) || vlen >= sizeof(val)) continue;
		memcpy(key, ts, klen);
		key[klen] = '\0';
		memcpy(val, eq + 1, vlen);
		val[vlen] = '\0';
		cb(key, val, ctx);
	}
}

static inline void
rw_ctrl_cpu_cb(const char *k, const char *v, void *ctx)
{
	rw_control_telem_t *t = (rw_control_telem_t *)ctx;
	int a, b;
	if (strcmp(k, "profile") == 0 && rw_ctrl_parse_i32(v, &a)) {
		t->cpu_profile = a; t->cpu_valid = true;
	} else if (strcmp(k, "perf_khz") == 0 && rw_ctrl_parse_pair_i32(v, &a, &b)) {
		t->perf_cur_khz = a; t->perf_max_khz = b; t->cpu_valid = true;
	} else if (strcmp(k, "prime_khz") == 0 && rw_ctrl_parse_pair_i32(v, &a, &b)) {
		t->prime_cur_khz = a; t->prime_max_khz = b; t->cpu_valid = true;
	} else if (strcmp(k, "busy0") == 0) {
		char tmp[16];
		size_t n = strlen(v);
		if (n > 0 && n < sizeof(tmp)) {
			if (v[n - 1] == '%') n--;
			memcpy(tmp, v, n); tmp[n] = '\0';
			if (rw_ctrl_parse_i32(tmp, &a)) t->busy0_pct = a;
		}
	} else if (strcmp(k, "busy1") == 0) {
		char tmp[16];
		size_t n = strlen(v);
		if (n > 0 && n < sizeof(tmp)) {
			if (v[n - 1] == '%') n--;
			memcpy(tmp, v, n); tmp[n] = '\0';
			if (rw_ctrl_parse_i32(tmp, &a)) t->busy1_pct = a;
		}
	} else if (strcmp(k, "soc_dc") == 0 && rw_ctrl_parse_i32(v, &a)) {
		t->soc_dc = a; t->cpu_valid = true;
	} else if (strcmp(k, "gpu_dc") == 0 && rw_ctrl_parse_i32(v, &a)) {
		t->gpu_dc = a;
	} else if (strcmp(k, "batt_dc") == 0 && rw_ctrl_parse_i32(v, &a)) {
		t->batt_dc = a;
	} else if (strcmp(k, "pbias") == 0 && rw_ctrl_parse_i32(v, &a)) {
		t->prime_bias = a;
	} else if (strcmp(k, "gov_eff") == 0 && rw_ctrl_parse_i32(v, &a)) {
		t->gov_eff = a;
	} else if (strcmp(k, "bslumb") == 0 && rw_ctrl_parse_pair_i32(v, &a, &b)) {
		t->gpu_bright_slumber = a;
	}
}

static inline void
rw_ctrl_gpu_cb(const char *k, const char *v, void *ctx)
{
	rw_control_telem_t *t = (rw_control_telem_t *)ctx;
	int a;
	if (strcmp(k, "cur_mhz") == 0 && rw_ctrl_parse_i32(v, &a)) {
		t->gpu_cur_mhz = a; t->gpu_valid = true;
	} else if (strcmp(k, "min_mhz") == 0 && rw_ctrl_parse_i32(v, &a)) {
		t->gpu_min_mhz = a; t->gpu_valid = true;
	} else if (strcmp(k, "max_mhz") == 0 && rw_ctrl_parse_i32(v, &a)) {
		t->gpu_max_mhz = a;
	} else if (strcmp(k, "max_cap_mhz") == 0 && rw_ctrl_parse_i32(v, &a)) {
		t->gpu_cap_mhz = a;
	} else if (strcmp(k, "lock_mhz") == 0 && rw_ctrl_parse_i32(v, &a)) {
		t->gpu_lock_mhz = a;
	}
}

static inline void
rw_ctrl_fan_cb(const char *k, const char *v, void *ctx)
{
	rw_control_telem_t *t = (rw_control_telem_t *)ctx;
	int iv;
	uint32_t uv;
	if (strcmp(k, "ready") == 0 && rw_ctrl_parse_u32(v, &uv)) {
		t->fan_ready = (uv != 0u); t->fan_valid = true;
	} else if (strcmp(k, "broken") == 0 && rw_ctrl_parse_u32(v, &uv)) {
		t->fan_broken = (uv != 0u);
	} else if (strcmp(k, "duty") == 0 && rw_ctrl_parse_i32(v, &iv)) {
		t->fan_duty = rw_ctrl_clamp_int(iv, 0, 100); t->fan_valid = true;
	} else if (strcmp(k, "want") == 0 && rw_ctrl_parse_i32(v, &iv)) {
		t->fan_want = rw_ctrl_clamp_int(iv, 0, 100);
	} else if (strcmp(k, "target") == 0 && rw_ctrl_parse_i32(v, &iv)) {
		t->fan_target = rw_ctrl_clamp_int(iv, 0, 100);
	} else if (strcmp(k, "auto") == 0 && rw_ctrl_parse_i32(v, &iv)) {
		t->fan_auto = rw_ctrl_clamp_int(iv, 0, 2); t->fan_valid = true;
	} else if (strcmp(k, "auto_duty") == 0 && rw_ctrl_parse_i32(v, &iv)) {
		t->fan_auto_duty = rw_ctrl_clamp_int(iv, 0, 100);
	} else if (strcmp(k, "running") == 0 && rw_ctrl_parse_u32(v, &uv)) {
		t->fan_running = (uv != 0u);
	} else if (strcmp(k, "dark_pause") == 0 && rw_ctrl_parse_u32(v, &uv)) {
		t->fan_dark_pause = (uv != 0u);
	} else if (strcmp(k, "rpm") == 0 && rw_ctrl_parse_u32(v, &uv)) {
		t->fan_rpm = (uv <= 60000u) ? uv : 0u; t->fan_valid = true;
	} else if (strcmp(k, "batt_dc") == 0 && rw_ctrl_parse_i32(v, &iv)) {
		t->fan_batt_dc = iv;
	} else if (strcmp(k, "soc_dc") == 0 && rw_ctrl_parse_i32(v, &iv)) {
		t->fan_soc_dc = iv;
	} else if (strcmp(k, "batt_soc") == 0 && rw_ctrl_parse_i32(v, &iv)) {
		t->fan_batt_soc = iv;
	} else if (strcmp(k, "stall") == 0 && rw_ctrl_parse_u32(v, &uv)) {
		t->fan_stalled = (uv != 0u);
	} else if (strcmp(k, "degraded") == 0 && rw_ctrl_parse_u32(v, &uv)) {
		t->fan_degraded = (uv != 0u);
	} else if (strcmp(k, "chgr") == 0 && rw_ctrl_parse_u32(v, &uv)) {
		t->fan_chgr = (uv != 0u);
	} else if (strcmp(k, "lowbatt") == 0 && rw_ctrl_parse_u32(v, &uv)) {
		t->fan_lowbatt = (uv != 0u);
	} else if (strcmp(k, "spin_min") == 0 && rw_ctrl_parse_u32(v, &uv)) {
		t->fan_spin_min = uv;
	}
}

static inline void
rw_ctrl_rgb_cb(const char *k, const char *v, void *ctx)
{
	rw_control_telem_t *t = (rw_control_telem_t *)ctx;
	int iv;
	uint32_t uv;
	if (strcmp(k, "ready") == 0 && rw_ctrl_parse_u32(v, &uv)) {
		t->rgb_ready = (uv != 0u); t->rgb_valid = true;
	} else if (strcmp(k, "broken") == 0 && rw_ctrl_parse_u32(v, &uv)) {
		t->rgb_broken = (uv != 0u);
	} else if (strcmp(k, "active") == 0 && rw_ctrl_parse_u32(v, &uv)) {
		t->rgb_active = (uv != 0u);
	} else if (strcmp(k, "dark_pause") == 0 && rw_ctrl_parse_u32(v, &uv)) {
		t->rgb_dark_pause = (uv != 0u);
	} else if (strcmp(k, "chip") == 0 && rw_ctrl_parse_hex_u32(v, &uv)) {
		t->rgb_chip = (int)(uv & 0xFFu);
	} else if (strcmp(k, "rev") == 0 && rw_ctrl_parse_hex_u32(v, &uv)) {
		t->rgb_rev = (int)(uv & 0xFFu);
	} else if (strcmp(k, "mode") == 0 && rw_ctrl_parse_i32(v, &iv)) {
		t->rgb_mode = rw_ctrl_clamp_int(iv, 0, 5); t->rgb_valid = true;
	} else if (strcmp(k, "color") == 0 && rw_ctrl_parse_hex_u32(v, &uv)) {
		t->rgb_color = uv & 0x00FFFFFFu;
	} else if (strcmp(k, "bright") == 0 && rw_ctrl_parse_i32(v, &iv)) {
		t->rgb_bright = rw_ctrl_clamp_int(iv, 0, 255);
	} else if (strcmp(k, "zones") == 0 && rw_ctrl_parse_i32(v, &iv)) {
		t->rgb_zones = rw_ctrl_clamp_int(iv, 0, RW_RGB_ZONE_ALL);
	} else if (strcmp(k, "imax") == 0 && rw_ctrl_parse_i32(v, &iv)) {
		t->rgb_imax = rw_ctrl_clamp_int(iv, 0, RW_RGB_IMAX_MAX);
	} else if (strcmp(k, "errs") == 0 && rw_ctrl_parse_u32(v, &uv)) {
		t->rgb_errs = uv;
	}
}

static inline bool
rw_control_parse_cpu_stats(const char *s, rw_control_telem_t *t)
{
	if (s == NULL || t == NULL) return false;
	t->cpu_valid = false;
	t->perf_max_khz = 0;
	t->prime_max_khz = 0;
	t->gov_eff = 1;
	t->gpu_bright_slumber = 2;
	rw_ctrl_iter_kv(s, rw_ctrl_cpu_cb, t);
	return t->cpu_valid;
}

static inline bool
rw_control_parse_gpu_stats(const char *s, rw_control_telem_t *t)
{
	if (s == NULL || t == NULL) return false;
	t->gpu_valid = false;
	t->gpu_cap_mhz = 0;
	rw_ctrl_iter_kv(s, rw_ctrl_gpu_cb, t);
	return t->gpu_valid;
}

static inline bool
rw_control_parse_fan_stats(const char *s, rw_control_telem_t *t)
{
	if (s == NULL || t == NULL) return false;
	t->fan_valid = false;
	rw_ctrl_iter_kv(s, rw_ctrl_fan_cb, t);
	return t->fan_valid;
}

static inline bool
rw_control_parse_rgb_stats(const char *s, rw_control_telem_t *t)
{
	if (s == NULL || t == NULL) return false;
	t->rgb_valid = false;
	rw_ctrl_iter_kv(s, rw_ctrl_rgb_cb, t);
	return t->rgb_valid;
}

static inline rw_perf_mode_t
rw_control_classify_live_perf(const rw_control_telem_t *t)
{
	if (t == NULL) return RW_PERF_BALANCED;
	if (t->cpu_profile <= 0) return RW_PERF_ECO;
	if (t->cpu_profile == 1) {
		if (t->gov_eff >= 2 || t->prime_bias == 0) return RW_PERF_ECO;
		if (t->gov_eff == 0 || t->prime_bias >= 2) return RW_PERF_RISE;
		if (t->gpu_cap_mhz >= 800 && t->gpu_cap_mhz < 1050) return RW_PERF_RISE;
		return RW_PERF_BALANCED;
	}
	return (t->gpu_min_mhz >= 600 || t->gpu_bright_slumber == 0) ? RW_PERF_DIABLO : RW_PERF_RISE;
}

static inline rw_perf_mode_t
rw_ctrl_resolve_daily_perf_mode(rw_perf_mode_t daily_mode, bool lowpower_active)
{
	return lowpower_active ? RW_PERF_ECO : daily_mode;
}

static inline rw_fan_policy_t
rw_control_classify_live_fan(const rw_control_telem_t *t)
{
	if (t == NULL) return RW_FAN_POLICY_OFF;
	if (t->fan_target > 0) return RW_FAN_POLICY_MANUAL;
	if (t->fan_auto == 1) return RW_FAN_POLICY_QUIET;
	if (t->fan_auto >= 2) return RW_FAN_POLICY_AUTO;
	return RW_FAN_POLICY_OFF;
}

#ifdef __cplusplus
}
#endif

#endif /* RW_CONTROL_CORE_H */
