/*
 * rw_rgb_core.h -- Shared constants, parser, and mode helpers for NX789J AW22127 RGB LED.
 */
#ifndef RW_RGB_CORE_H
#define RW_RGB_CORE_H

#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef enum {
	RW_RGB_MODE_OFF     = 0,
	RW_RGB_MODE_SOLID   = 1,
	RW_RGB_MODE_BREATHE = 2,
	RW_RGB_MODE_RAINBOW = 3,
	RW_RGB_MODE_GAMING  = 4,
	RW_RGB_MODE_CYBER   = 5,
} rw_rgb_mode_t;

#define RW_RGB_ZONE_TRIGGERS 0x1
#define RW_RGB_ZONE_FAN      0x2
#define RW_RGB_ZONE_LOGO     0x4
#define RW_RGB_ZONE_ALL      0x7

#define RW_RGB_IMAX_DEFAULT  9
#define RW_RGB_IMAX_MAX      12

typedef struct {
	bool     valid;
	bool     ready;
	bool     broken;
	bool     active;
	bool     dark_pause;
	unsigned chip_id;
	unsigned chip_rev;
	int      mode;
	unsigned color;
	int      bright;
	int      zones;
	int      imax;
	unsigned r02;
	unsigned r04;
	unsigned r0b;
	unsigned g173;
	unsigned applies;
	unsigned errs;
	unsigned resets;
} rw_rgb_telemetry_t;

static inline bool
rw_rgb_is_valid_on_mode(rw_rgb_mode_t m)
{
	return m >= RW_RGB_MODE_SOLID && m <= RW_RGB_MODE_CYBER;
}

static inline const char *
rw_rgb_mode_cli_name(rw_rgb_mode_t m)
{
	switch (m) {
	case RW_RGB_MODE_OFF:     return "off";
	case RW_RGB_MODE_SOLID:   return "solid";
	case RW_RGB_MODE_BREATHE: return "breathe";
	case RW_RGB_MODE_RAINBOW: return "rainbow";
	case RW_RGB_MODE_GAMING:  return "gaming";
	case RW_RGB_MODE_CYBER:   return "cyber";
	default:                  return NULL;
	}
}

static inline bool
rw_rgb_parse_mode(const char *s, rw_rgb_mode_t *out)
{
	if (s == NULL || out == NULL) {
		return false;
	}
	if (strcmp(s, "off") == 0 || strcmp(s, "0") == 0) { *out = RW_RGB_MODE_OFF; return true; }
	if (strcmp(s, "solid") == 0 || strcmp(s, "1") == 0) { *out = RW_RGB_MODE_SOLID; return true; }
	if (strcmp(s, "breathe") == 0 || strcmp(s, "2") == 0) { *out = RW_RGB_MODE_BREATHE; return true; }
	if (strcmp(s, "rainbow") == 0 || strcmp(s, "3") == 0) { *out = RW_RGB_MODE_RAINBOW; return true; }
	if (strcmp(s, "gaming") == 0 || strcmp(s, "4") == 0) { *out = RW_RGB_MODE_GAMING; return true; }
	if (strcmp(s, "cyber") == 0 || strcmp(s, "5") == 0) { *out = RW_RGB_MODE_CYBER; return true; }
	return false;
}

static inline const char *
rw_rgb_mode_label(rw_rgb_mode_t m, bool zh)
{
	switch (m) {
	case RW_RGB_MODE_OFF:     return zh ? "关闭" : "Off";
	case RW_RGB_MODE_SOLID:   return zh ? "常亮光效" : "Solid";
	case RW_RGB_MODE_BREATHE: return zh ? "红魔呼吸" : "Breathe";
	case RW_RGB_MODE_RAINBOW: return zh ? "幻彩彩虹" : "Rainbow";
	case RW_RGB_MODE_GAMING:  return zh ? "电竞流光" : "Gaming";
	case RW_RGB_MODE_CYBER:   return zh ? "赛博霓虹" : "Cyber";
	default:                  return zh ? "关闭" : "Off";
	}
}

static inline bool
rw_rgb_parse_stats(const char *raw, rw_rgb_telemetry_t *out)
{
	if (raw == NULL || out == NULL) {
		return false;
	}
	memset(out, 0, sizeof(*out));
	unsigned ready = 0, broken = 0, active = 0, dark = 0;
	int matched = sscanf(raw,
	    "ready=%u broken=%u chip=0x%x rev=0x%x active=%u dark_pause=%u "
	    "mode=%d color=0x%x bright=%d zones=%d imax=%d "
	    "r02=0x%x r04=0x%x r0b=0x%x g173=%u "
	    "applies=%u errs=%u resets=%u",
	    &ready, &broken, &out->chip_id, &out->chip_rev, &active, &dark,
	    &out->mode, &out->color, &out->bright, &out->zones, &out->imax,
	    &out->r02, &out->r04, &out->r0b, &out->g173,
	    &out->applies, &out->errs, &out->resets);
	if (matched < 15) {
		return false;
	}
	out->ready = (ready != 0u);
	out->broken = (broken != 0u);
	out->active = (active != 0u);
	out->dark_pause = (dark != 0u);
	out->valid = true;
	return true;
}

#endif /* RW_RGB_CORE_H */
