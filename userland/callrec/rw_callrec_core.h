/*
 * rw_callrec_core.h -- Pure-C11 config, call-trigger FSM, filename sanitizer & retention GC
 *
 * Phase 1 pure userland call recorder for Phone, WeChat, QQ, WeCom, DingTalk, Feishu.
 * Compliance defaults: enabled=0, zero third-party app injection.
 */
#ifndef RW_CALLREC_CORE_H
#define RW_CALLREC_CORE_H

#include <ctype.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#ifdef __cplusplus
extern "C" {
#endif

#define RW_CALLREC_CONF_PATH       "/private/var/hakios/callrec.conf"
#define RW_CALLREC_LIVE_STATE_PATH "/private/var/tmp/rw_callrec_live.state"
#define RW_CALLREC_DEFAULT_DIR     "/private/var/mobile/Media/CallRecordings"
#define RW_CALLREC_DEFAULT_MIN_S 3u
#define RW_CALLREC_DEFAULT_RET_D 30u
#define RW_CALLREC_DEFAULT_DEBOUNCE_MS 1500u
#define RW_CALLREC_DEFAULT_ONSET_MS    250u

/* Voice modes matching redwood_audio.h */
#define RW_VOICE_NORMAL          0u
#define RW_VOICE_SPEAKER         1u
#define RW_VOICE_EARPIECE        2u

/* Audio routes matching audio_plugin.c */
#define RW_AUDIO_ROUTE_SPEAKER   0u
#define RW_AUDIO_ROUTE_RECEIVER  1u
#define RW_AUDIO_ROUTE_BT_A2DP   2u
#define RW_AUDIO_ROUTE_BT_HFP    3u
#define RW_AUDIO_ROUTE_USBC      4u

/* Downlink RX activity gate for non-CallKit VoIP auto-recording */
#define RW_CALLREC_RX_SILENCE_THRESH 8
#define RW_CALLREC_MIN_VOIP_RX_FRAMES 24000u /* 0.50 s @ 48 kHz */
#define RW_CALLREC_MIN_VOIP_RX_ACTIVE 12000u /* 0.25 s non-silent RX @ 48 kHz */

static inline bool
rw_callrec_voip_has_rx_activity(uint64_t rx_frames_received, uint64_t rx_nonzero_frames)
{
	return rx_frames_received >= RW_CALLREC_MIN_VOIP_RX_FRAMES &&
	    rx_nonzero_frames >= RW_CALLREC_MIN_VOIP_RX_ACTIVE;
}

enum rw_callrec_app {
	RW_APP_NONE     = -1,
	RW_APP_PHONE    = 0,
	RW_APP_WECHAT   = 1,
	RW_APP_QQ       = 2,
	RW_APP_WECOM    = 3,
	RW_APP_DINGTALK = 4,
	RW_APP_FEISHU   = 5,
	RW_APP_COUNT    = 6,
	RW_APP_MANUAL   = 6,
};

#define RW_APP_BIT(a)       (1u << (unsigned)(a))
#define RW_APP_MASK_ALL     ((1u << RW_APP_COUNT) - 1u)
#define RW_APP_MASK_VOIP    (RW_APP_MASK_ALL & ~RW_APP_BIT(RW_APP_PHONE))

static inline const char *
rw_callrec_app_name(enum rw_callrec_app app)
{
	switch (app) {
	case RW_APP_PHONE:    return "phone";
	case RW_APP_WECHAT:   return "wechat";
	case RW_APP_QQ:       return "qq";
	case RW_APP_WECOM:    return "wecom";
	case RW_APP_DINGTALK: return "dingtalk";
	case RW_APP_FEISHU:   return "feishu";
	case RW_APP_MANUAL:   return "manual";
	default:              return "voip";
	}
}

static inline enum rw_callrec_app
rw_callrec_match_proc_comm(const char *comm)
{
	if (comm == NULL || comm[0] == '\0') {
		return RW_APP_NONE;
	}
	if (strcmp(comm, "WeChat") == 0) {
		return RW_APP_WECHAT;
	}
	if (strcmp(comm, "QQ") == 0 || strstr(comm, "mqq") != NULL || strcmp(comm, "MobileQQ") == 0) {
		return RW_APP_QQ;
	}
	if (strstr(comm, "WeWork") != NULL || strstr(comm, "WXWork") != NULL ||
	    strstr(comm, "EnterpriseWeCh") != NULL) {
		return RW_APP_WECOM;
	}
	if (strstr(comm, "DingTalk") != NULL) {
		return RW_APP_DINGTALK;
	}
	if (strstr(comm, "Feishu") != NULL || strstr(comm, "Lark") != NULL) {
		return RW_APP_FEISHU;
	}
	return RW_APP_NONE;
}

static inline const char *
rw_callrec_app_bundle_id(enum rw_callrec_app app)
{
	switch (app) {
	case RW_APP_PHONE:    return "com.apple.mobilephone";
	case RW_APP_WECHAT:   return "com.tencent.xin";
	case RW_APP_QQ:       return "com.tencent.mqq";
	case RW_APP_WECOM:    return "com.tencent.ww";
	case RW_APP_DINGTALK: return "com.laiwang.DingTalk";
	case RW_APP_FEISHU:   return "com.bytedance.ee.lark";
	default:              return "";
	}
}

static inline enum rw_callrec_app
rw_callrec_app_from_name(const char *name)
{
	if (name == NULL) {
		return RW_APP_NONE;
	}
	if (strcmp(name, "phone") == 0)    return RW_APP_PHONE;
	if (strcmp(name, "wechat") == 0)   return RW_APP_WECHAT;
	if (strcmp(name, "qq") == 0)       return RW_APP_QQ;
	if (strcmp(name, "wecom") == 0)    return RW_APP_WECOM;
	if (strcmp(name, "dingtalk") == 0) return RW_APP_DINGTALK;
	if (strcmp(name, "feishu") == 0)   return RW_APP_FEISHU;
	return RW_APP_NONE;
}

static inline enum rw_callrec_app
rw_callrec_app_from_bundle_id(const char *bundle_id)
{
	if (bundle_id == NULL) {
		return RW_APP_NONE;
	}
	for (int i = 0; i < RW_APP_COUNT; i++) {
		if (strcmp(bundle_id, rw_callrec_app_bundle_id((enum rw_callrec_app)i)) == 0) {
			return (enum rw_callrec_app)i;
		}
	}
	return RW_APP_NONE;
}

struct rw_callrec_config {
	int enabled;                    /* default 0 (compliance) */
	uint32_t app_mask;              /* bitmask of RW_APP_* allowed when enabled=1 */
	int stereo;                     /* 1=stereo (L=TX self, R=RX remote), 0=mono mix */
	uint32_t min_duration_s;        /* discard recordings shorter than this */
	uint32_t retention_days;        /* auto-delete .m4a older than this (0=keep forever) */
	uint32_t hangup_debounce_ms;    /* hangup grace window before closing file */
	char output_dir[256];
};

static inline void
rw_callrec_config_default(struct rw_callrec_config *cfg)
{
	if (cfg == NULL) {
		return;
	}
	memset(cfg, 0, sizeof(*cfg));
	cfg->enabled = 0; /* compliance default OFF */
	cfg->app_mask = RW_APP_MASK_ALL;
	cfg->stereo = 1;
	cfg->min_duration_s = RW_CALLREC_DEFAULT_MIN_S;
	cfg->retention_days = RW_CALLREC_DEFAULT_RET_D;
	cfg->hangup_debounce_ms = RW_CALLREC_DEFAULT_DEBOUNCE_MS;
	snprintf(cfg->output_dir, sizeof(cfg->output_dir), "%s", RW_CALLREC_DEFAULT_DIR);
}

static inline bool
rw_callrec_app_allowed(const struct rw_callrec_config *cfg, enum rw_callrec_app app)
{
	if (cfg == NULL || !cfg->enabled) {
		return false;
	}
	if (app >= 0 && app < RW_APP_COUNT) {
		return (cfg->app_mask & RW_APP_BIT(app)) != 0u;
	}
	/* Unknown generic VoIP full-duplex: allowed only if at least one VoIP app is whitelisted. */
	return (cfg->app_mask & RW_APP_MASK_VOIP) != 0u;
}

static inline void
rw_callrec_trim(char *s)
{
	size_t len = strlen(s);
	while (len > 0 && (s[len - 1] == '\n' || s[len - 1] == '\r' || s[len - 1] == ' ' || s[len - 1] == '\t')) {
		s[--len] = '\0';
	}
	char *p = s;
	while (*p == ' ' || *p == '\t') {
		p++;
	}
	if (p != s) {
		memmove(s, p, strlen(p) + 1);
	}
}

static inline bool
rw_callrec_parse_u32(const char *val, uint32_t max_val, uint32_t *out)
{
	if (val == NULL || *val == '\0') {
		return false;
	}
	char *end = NULL;
	unsigned long v = strtoul(val, &end, 10);
	if (end == val || *end != '\0' || v > max_val) {
		return false;
	}
	*out = (uint32_t)v;
	return true;
}

static inline bool
rw_callrec_parse_bool(const char *val, int *out)
{
	if (val == NULL) {
		return false;
	}
	if (strcmp(val, "1") == 0 || strcmp(val, "true") == 0 || strcmp(val, "yes") == 0 || strcmp(val, "on") == 0) {
		*out = 1;
		return true;
	}
	if (strcmp(val, "0") == 0 || strcmp(val, "false") == 0 || strcmp(val, "no") == 0 || strcmp(val, "off") == 0) {
		*out = 0;
		return true;
	}
	return false;
}

static inline void
rw_callrec_config_parse_line(struct rw_callrec_config *cfg, const char *raw_line)
{
	char line[384];
	snprintf(line, sizeof(line), "%s", raw_line);
	rw_callrec_trim(line);
	if (line[0] == '\0' || line[0] == '#') {
		return;
	}
	char *eq = strchr(line, '=');
	if (eq == NULL) {
		return;
	}
	*eq = '\0';
	char *key = line;
	char *val = eq + 1;
	rw_callrec_trim(key);
	rw_callrec_trim(val);

	if (strcmp(key, "enabled") == 0) {
		int b = 0;
		if (rw_callrec_parse_bool(val, &b)) {
			cfg->enabled = b;
		}
	} else if (strcmp(key, "mode") == 0) {
		if (strcmp(val, "stereo") == 0) {
			cfg->stereo = 1;
		} else if (strcmp(val, "mono") == 0) {
			cfg->stereo = 0;
		}
	} else if (strcmp(key, "min_duration_s") == 0) {
		uint32_t u = 0;
		if (rw_callrec_parse_u32(val, 3600u, &u)) {
			cfg->min_duration_s = u;
		}
	} else if (strcmp(key, "retention_days") == 0) {
		uint32_t u = 0;
		if (rw_callrec_parse_u32(val, 3650u, &u)) {
			cfg->retention_days = u;
		}
	} else if (strcmp(key, "hangup_debounce_ms") == 0) {
		uint32_t u = 0;
		if (rw_callrec_parse_u32(val, 30000u, &u)) {
			cfg->hangup_debounce_ms = u;
		}
	} else if (strcmp(key, "output_dir") == 0) {
		if (val[0] == '/' && strstr(val, "..") == NULL && strlen(val) < sizeof(cfg->output_dir)) {
			snprintf(cfg->output_dir, sizeof(cfg->output_dir), "%s", val);
		}
	} else if (strncmp(key, "app.", 4) == 0) {
		enum rw_callrec_app app = rw_callrec_app_from_name(key + 4);
		int b = 0;
		if (app != RW_APP_NONE && rw_callrec_parse_bool(val, &b)) {
			if (b) {
				cfg->app_mask |= RW_APP_BIT(app);
			} else {
				cfg->app_mask &= ~RW_APP_BIT(app);
			}
		}
	}
}

static inline void
rw_callrec_config_parse(struct rw_callrec_config *cfg, const char *text)
{
	rw_callrec_config_default(cfg);
	if (text == NULL) {
		return;
	}
	const char *p = text;
	while (*p != '\0') {
		const char *nl = strchr(p, '\n');
		size_t len = (nl != NULL) ? (size_t)(nl - p) : strlen(p);
		char line[384];
		if (len >= sizeof(line)) {
			len = sizeof(line) - 1u;
		}
		memcpy(line, p, len);
		line[len] = '\0';
		rw_callrec_config_parse_line(cfg, line);
		if (nl == NULL) {
			break;
		}
		p = nl + 1;
	}
}

static inline int
rw_callrec_config_format(const struct rw_callrec_config *cfg, char *out, size_t out_sz)
{
	if (cfg == NULL || out == NULL || out_sz == 0u) {
		return -1;
	}
	return snprintf(out, out_sz,
	    "# Redwood Phase 1 Pure-Userland Auto Call Recorder Config\n"
	    "# Compliance default: enabled=0\n"
	    "enabled=%d\n"
	    "mode=%s\n"
	    "min_duration_s=%u\n"
	    "retention_days=%u\n"
	    "hangup_debounce_ms=%u\n"
	    "output_dir=%s\n"
	    "app.phone=%d\n"
	    "app.wechat=%d\n"
	    "app.qq=%d\n"
	    "app.wecom=%d\n"
	    "app.dingtalk=%d\n"
	    "app.feishu=%d\n",
	    cfg->enabled ? 1 : 0,
	    cfg->stereo ? "stereo" : "mono",
	    cfg->min_duration_s,
	    cfg->retention_days,
	    cfg->hangup_debounce_ms,
	    cfg->output_dir[0] ? cfg->output_dir : RW_CALLREC_DEFAULT_DIR,
	    (cfg->app_mask & RW_APP_BIT(RW_APP_PHONE)) ? 1 : 0,
	    (cfg->app_mask & RW_APP_BIT(RW_APP_WECHAT)) ? 1 : 0,
	    (cfg->app_mask & RW_APP_BIT(RW_APP_QQ)) ? 1 : 0,
	    (cfg->app_mask & RW_APP_BIT(RW_APP_WECOM)) ? 1 : 0,
	    (cfg->app_mask & RW_APP_BIT(RW_APP_DINGTALK)) ? 1 : 0,
	    (cfg->app_mask & RW_APP_BIT(RW_APP_FEISHU)) ? 1 : 0);
}

static inline bool
rw_callrec_config_load(struct rw_callrec_config *cfg, const char *file_path)
{
	rw_callrec_config_default(cfg);
	if (file_path == NULL) {
		file_path = RW_CALLREC_CONF_PATH;
	}
	FILE *fp = fopen(file_path, "r");
	if (fp == NULL) {
		return false;
	}
	char buf[4096];
	size_t n = fread(buf, 1, sizeof(buf) - 1u, fp);
	fclose(fp);
	buf[n] = '\0';
	rw_callrec_config_parse(cfg, buf);
	return true;
}

static inline bool
rw_callrec_config_save(const struct rw_callrec_config *cfg, const char *file_path)
{
	if (cfg == NULL) {
		return false;
	}
	if (file_path == NULL) {
		file_path = RW_CALLREC_CONF_PATH;
	}
	char buf[2048];
	int n = rw_callrec_config_format(cfg, buf, sizeof(buf));
	if (n <= 0 || (size_t)n >= sizeof(buf)) {
		return false;
	}
	char tmp[512];
	int tn = snprintf(tmp, sizeof(tmp), "%s.tmp", file_path);
	if (tn <= 0 || (size_t)tn >= sizeof(tmp)) {
		return false;
	}
	FILE *fp = fopen(tmp, "w");
	if (fp == NULL) {
		return false;
	}
	bool ok = fwrite(buf, 1, (size_t)n, fp) == (size_t)n;
	if (fflush(fp) != 0) {
		ok = false;
	}
	if (fclose(fp) != 0) {
		ok = false;
	}
	if (!ok) {
		remove(tmp);
		return false;
	}
	if (rename(tmp, file_path) != 0) {
		remove(tmp);
		return false;
	}
	return true;
}

/* ---- Call-trigger state machine ------------------------------------------------------------------- */

enum rw_callrec_state {
	RW_FSM_IDLE            = 0,
	RW_FSM_CANDIDATE       = 1,
	RW_FSM_RECORDING       = 2,
	RW_FSM_HANGUP_DEBOUNCE = 3,
};

enum rw_callrec_action {
	RW_FSM_ACT_NONE         = 0,
	RW_FSM_ACT_START        = 1,
	RW_FSM_ACT_STOP_KEEP    = 2,
	RW_FSM_ACT_STOP_DISCARD = 3,
};

struct rw_callrec_signals {
	uint64_t now_ms;
	bool callkit_active;
	enum rw_callrec_app detected_app; /* RW_APP_NONE if unknown */
	uint32_t voice_mode;              /* RW_VOICE_* */
	uint32_t rx_running;              /* Speaker/Receiver running */
	uint32_t tx_running;              /* Codec running */
	uint32_t tx_decim;                /* 1=48k, 2=24k, 3=16k */
	bool siri_suspended;
	bool rx_ref_active;               /* VPIO playback ref active */
	uint32_t active_route;
};

struct rw_callrec_fsm {
	enum rw_callrec_state state;
	enum rw_callrec_app active_app;
	uint64_t candidate_since_ms;
	uint64_t rec_start_ms;
	uint64_t hangup_since_ms;
	bool started_via_callkit;
};

static inline void
rw_callrec_fsm_init(struct rw_callrec_fsm *fsm)
{
	if (fsm == NULL) {
		return;
	}
	memset(fsm, 0, sizeof(*fsm));
	fsm->state = RW_FSM_IDLE;
	fsm->active_app = RW_APP_NONE;
}

static inline bool
rw_callrec_is_passive_siri(const struct rw_callrec_signals *sig)
{
	return sig->tx_running == 1u && sig->tx_decim == 3u &&
	    !sig->callkit_active && !sig->rx_ref_active;
}

static inline bool
rw_callrec_signal_active(const struct rw_callrec_config *cfg,
    const struct rw_callrec_signals *sig, enum rw_callrec_app *resolved_app)
{
	enum rw_callrec_app app = sig->detected_app;
	if (sig->callkit_active) {
		if (app == RW_APP_NONE) {
			app = RW_APP_PHONE;
		}
		if (resolved_app != NULL) {
			*resolved_app = app;
		}
		return rw_callrec_app_allowed(cfg, app);
	}

	/*
	 * Non-CallKit VoIP call detection (WeChat/QQ/WeCom/DingTalk/Feishu):
	 * Require BOTH active full-duplex I/O AND a voice-call mode/route so that:
	 *  - WeType/Doubao PlayAndRecord voice IME (tx only, even if iOS sets 'earp') is NOT recorded
	 *  - earpiece/speaker voice message playback (rx only, or + passive 16 kHz Hey Siri) is NOT recorded
	 *  - music/video playback + normal-mode mic capture (no VPIO/earp/BT HFP) is NOT recorded
	 */
	bool full_duplex_io = (sig->rx_running > 0u && sig->tx_running > 0u &&
	    !sig->siri_suspended && !rw_callrec_is_passive_siri(sig));
	if (!full_duplex_io) {
		return false;
	}
	bool voice_call_mode = (sig->voice_mode == RW_VOICE_EARPIECE) ||
	    (sig->voice_mode == RW_VOICE_SPEAKER) ||
	    sig->rx_ref_active ||
	    (sig->active_route == RW_AUDIO_ROUTE_BT_HFP);
	if (!voice_call_mode) {
		return false;
	}
	if (resolved_app != NULL) {
		*resolved_app = app;
	}
	return rw_callrec_app_allowed(cfg, app);
}

static inline enum rw_callrec_action
rw_callrec_fsm_step(struct rw_callrec_fsm *fsm, const struct rw_callrec_config *cfg,
    const struct rw_callrec_signals *sig)
{
	if (fsm == NULL || cfg == NULL || sig == NULL) {
		return RW_FSM_ACT_NONE;
	}

	/* Master disable immediately stops any active recording respecting min duration. */
	if (!cfg->enabled) {
		if (fsm->state == RW_FSM_RECORDING || fsm->state == RW_FSM_HANGUP_DEBOUNCE) {
			uint64_t end_ms = (fsm->state == RW_FSM_HANGUP_DEBOUNCE) ?
			    fsm->hangup_since_ms : sig->now_ms;
			uint64_t dur_ms = (end_ms >= fsm->rec_start_ms) ? (end_ms - fsm->rec_start_ms) : 0u;
			fsm->state = RW_FSM_IDLE;
			fsm->active_app = RW_APP_NONE;
			fsm->started_via_callkit = false;
			return (dur_ms >= (uint64_t)cfg->min_duration_s * 1000u) ?
			    RW_FSM_ACT_STOP_KEEP : RW_FSM_ACT_STOP_DISCARD;
		}
		fsm->state = RW_FSM_IDLE;
		fsm->active_app = RW_APP_NONE;
		return RW_FSM_ACT_NONE;
	}

	enum rw_callrec_app app = RW_APP_NONE;
	bool active = rw_callrec_signal_active(cfg, sig, &app);

	switch (fsm->state) {
	case RW_FSM_IDLE:
		if (active) {
			if (sig->callkit_active) {
				fsm->state = RW_FSM_RECORDING;
				fsm->active_app = app;
				fsm->rec_start_ms = sig->now_ms;
				fsm->started_via_callkit = true;
				return RW_FSM_ACT_START;
			}
			fsm->state = RW_FSM_CANDIDATE;
			fsm->active_app = app;
			fsm->candidate_since_ms = sig->now_ms;
			fsm->started_via_callkit = false;
		}
		break;

	case RW_FSM_CANDIDATE:
		if (!active) {
			fsm->state = RW_FSM_IDLE;
			fsm->active_app = RW_APP_NONE;
			break;
		}
		if (app != RW_APP_NONE) {
			fsm->active_app = app;
		}
		if (sig->callkit_active ||
		    (sig->now_ms >= fsm->candidate_since_ms &&
		     sig->now_ms - fsm->candidate_since_ms >= RW_CALLREC_DEFAULT_ONSET_MS)) {
			fsm->state = RW_FSM_RECORDING;
			fsm->rec_start_ms = sig->now_ms;
			fsm->started_via_callkit = sig->callkit_active;
			return RW_FSM_ACT_START;
		}
		break;

	case RW_FSM_RECORDING:
		if (active) {
			if (fsm->active_app == RW_APP_NONE && app != RW_APP_NONE) {
				fsm->active_app = app;
			}
		} else {
			fsm->state = RW_FSM_HANGUP_DEBOUNCE;
			fsm->hangup_since_ms = sig->now_ms;
		}
		break;

	case RW_FSM_HANGUP_DEBOUNCE:
		if (active) {
			/* Re-established within grace window (e.g. speaker<->receiver switch). */
			fsm->state = RW_FSM_RECORDING;
			if (fsm->active_app == RW_APP_NONE && app != RW_APP_NONE) {
				fsm->active_app = app;
			}
			break;
		}
		if (sig->now_ms >= fsm->hangup_since_ms &&
		    sig->now_ms - fsm->hangup_since_ms >= cfg->hangup_debounce_ms) {
			uint64_t dur_ms = (fsm->hangup_since_ms >= fsm->rec_start_ms) ?
			    (fsm->hangup_since_ms - fsm->rec_start_ms) : 0u;
			fsm->state = RW_FSM_IDLE;
			fsm->active_app = RW_APP_NONE;
			fsm->started_via_callkit = false;
			return (dur_ms >= (uint64_t)cfg->min_duration_s * 1000u) ?
			    RW_FSM_ACT_STOP_KEEP : RW_FSM_ACT_STOP_DISCARD;
		}
		break;
	}
	return RW_FSM_ACT_NONE;
}

/* ---- Filename sanitizer & formatter --------------------------------------------------------------- */

static inline void
rw_callrec_sanitize_token(const char *in, char *out, size_t out_sz, const char *fallback)
{
	if (out == NULL || out_sz == 0u) {
		return;
	}
	size_t w = 0u;
	bool last_us = true; /* prevents leading '_' */
	if (in != NULL) {
		for (size_t i = 0u; in[i] != '\0' && w + 1u < out_sz; i++) {
			unsigned char c = (unsigned char)in[i];
			if ((c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') ||
			    (c >= '0' && c <= '9') || c == '-') {
				out[w++] = (char)c;
				last_us = false;
			} else if (c == '.' && i > 0u && in[i - 1u] == '.') {
				/* Collapse traversal dots */
				continue;
			} else {
				if (!last_us) {
					out[w++] = '_';
					last_us = true;
				}
			}
		}
	}
	while (w > 0u && (out[w - 1u] == '_' || out[w - 1u] == '-')) {
		w--;
	}
	if (w == 0u && fallback != NULL) {
		snprintf(out, out_sz, "%s", fallback);
	} else {
		out[w] = '\0';
	}
}

static inline int
rw_callrec_format_filename(char *out, size_t out_sz, const struct tm *tm_val,
    const char *source, const char *label, bool is_temp)
{
	if (out == NULL || out_sz == 0u || tm_val == NULL) {
		return -1;
	}
	char clean_src[24];
	char clean_lbl[41];
	rw_callrec_sanitize_token(source, clean_src, sizeof(clean_src), "voip");
	rw_callrec_sanitize_token(label, clean_lbl, sizeof(clean_lbl), "call");
	for (size_t i = 0u; clean_src[i] != '\0'; i++) {
		clean_src[i] = (char)tolower((unsigned char)clean_src[i]);
	}
	int n = snprintf(out, out_sz, "%04d%02d%02d_%02d%02d%02d_%s_%s.%s",
	    tm_val->tm_year + 1900,
	    tm_val->tm_mon + 1,
	    tm_val->tm_mday,
	    tm_val->tm_hour,
	    tm_val->tm_min,
	    tm_val->tm_sec,
	    clean_src,
	    clean_lbl,
	    is_temp ? "m4a.tmp" : "m4a");
	return (n > 0 && (size_t)n < out_sz) ? n : -1;
}

static inline bool
rw_callrec_is_safe_basename(const char *name)
{
	if (name == NULL || name[0] == '\0') {
		return false;
	}
	if (strstr(name, "..") != NULL || strchr(name, '/') != NULL || strchr(name, '\\') != NULL) {
		return false;
	}
	size_t len = strlen(name);
	if (len < 5u || len > 128u) {
		return false;
	}
	if (strcmp(name + len - 4u, ".m4a") != 0) {
		return false;
	}
	for (size_t i = 0u; i < len - 4u; i++) {
		unsigned char c = (unsigned char)name[i];
		if (!((c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') ||
		      (c >= '0' && c <= '9') || c == '_' || c == '-')) {
			return false;
		}
	}
	return true;
}

/* ---- Retention GC planner ------------------------------------------------------------------------- */

static inline bool
rw_callrec_gc_should_delete(const char *basename, int64_t mtime_s, int64_t now_s,
    uint32_t retention_days)
{
	if (retention_days == 0u) {
		return false;
	}
	if (!rw_callrec_is_safe_basename(basename)) {
		return false;
	}
	if (now_s <= mtime_s) {
		return false;
	}
	int64_t max_age_s = (int64_t)retention_days * 86400LL;
	return (now_s - mtime_s) > max_age_s;
}

#ifdef __cplusplus
}
#endif

#endif /* RW_CALLREC_CORE_H */
