/*
 * rw_usbmode_core.h -- Pure C state helper, hw.nx789j_usb_mux_stats parser,
 * UI formatter, and strict rw-usbctl argument validator for NX789J Apple USB
 * Device Mode toggle.
 *
 * Shared verbatim between:
 *   - RedwoodUSBModeModule.bundle (ControlCenterUIKit native iOS 26.6.2 module)
 *   - rw-usbctl (optional setuid-root EPERM fallback helper)
 *   - userland/cc_usbmode/test_cc_usbmode_host.py (host ASan+UBSan unit tests)
 */
#ifndef RW_USBMODE_CORE_H
#define RW_USBMODE_CORE_H

#include <errno.h>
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

#define RW_USBMODE_SYSCTL_MODE       "hw.nx789j_usb_mode"
#define RW_USBMODE_SYSCTL_APPLE_NCM  "hw.nx789j_usb_apple_ncm"
#define RW_USBMODE_SYSCTL_MUX_STATS  "hw.nx789j_usb_mux_stats"
#define RW_USBMODE_NCM_DISABLE_PATH  "/var/jb/.usb_apple_ncm_disabled"

typedef struct {
	bool     valid;
	uint32_t mode;          /* 0 = Debug (0x1209:0x316E), 1 = Apple USB (0x05AC:0x12A8) */
	bool     apple_mode;
	bool     enabled;
	bool     active;
	int      open_count;    /* >0 when redwood_usbmuxd holds /dev/redwood-mux open */
	int      host_notified; /* >0 when AppleUSBMuxNotifyHost(true) active */
	int      owner_pid;     /* -1 if omitted (Wave-5/6), >=0 on Wave-7+ */
	int      apple_ncm;     /* -1 if unavailable/omitted, >=0 when reported */
	uint32_t max_packet;
	uint32_t generation;
	uint32_t rx_ring;
	uint32_t tx_ring;
	uint64_t rx_bytes;
	uint64_t tx_bytes;
	uint64_t resets;
	uint64_t drops;
} rw_usbmode_telemetry_t;

typedef struct {
	const char *name;
	int         value;
	bool        ignore_enoent;
} rw_usbmode_sysctl_step_t;

typedef int (*rw_usbmode_sysctl_set_fn)(const char *name, int val, void *ctx);

/*
 * Return true iff Apple USB mode is requested and the runtime NCM kill-switch
 * (/var/jb/.usb_apple_ncm_disabled) is absent.
 */
static inline bool
rw_usbmode_should_enable_apple_ncm(bool apple_mode, bool ncm_disabled_flag)
{
	return apple_mode && !ncm_disabled_flag;
}

/*
 * Older kernels lack hw.nx789j_usb_apple_ncm and return ENOENT; treat only
 * ENOENT as gracefully ignorable so EPERM/EACCES still triggers root helper fallback.
 */
static inline bool
rw_usbmode_is_ncm_sysctl_ignorable_errno(int err)
{
	return err == ENOENT;
}

static inline bool
rw_usbmode_is_perm_errno(int err)
{
	return err == EPERM || err == EACCES;
}

/*
 * Build the ordered 2-step sysctl apply sequence:
 *   - Apple mode: write hw.nx789j_usb_apple_ncm BEFORE hw.nx789j_usb_mode=1 so
 *     the single DWC3 mode-switch enumerates PTP + USBMux + CDC-NCM together.
 *   - Debug mode: reset hw.nx789j_usb_mode=0 FIRST, then reset hw.nx789j_usb_apple_ncm=0.
 */
static inline size_t
rw_usbmode_build_apply_plan(bool apple_mode, bool ncm_disabled_flag,
    rw_usbmode_sysctl_step_t steps[2])
{
	if (steps == NULL) {
		return 0u;
	}
	int mode_val = apple_mode ? 1 : 0;
	int ncm_val = rw_usbmode_should_enable_apple_ncm(apple_mode, ncm_disabled_flag) ? 1 : 0;

	if (apple_mode) {
		steps[0].name = RW_USBMODE_SYSCTL_APPLE_NCM;
		steps[0].value = ncm_val;
		steps[0].ignore_enoent = true;
		steps[1].name = RW_USBMODE_SYSCTL_MODE;
		steps[1].value = mode_val;
		steps[1].ignore_enoent = false;
	} else {
		steps[0].name = RW_USBMODE_SYSCTL_MODE;
		steps[0].value = mode_val;
		steps[0].ignore_enoent = false;
		steps[1].name = RW_USBMODE_SYSCTL_APPLE_NCM;
		steps[1].value = 0;
		steps[1].ignore_enoent = true;
	}
	return 2u;
}

static inline int
rw_usbmode_execute_apply_plan(bool apple_mode, bool ncm_disabled_flag,
    rw_usbmode_sysctl_set_fn setter, void *ctx, const char **failed_sysctl_out)
{
	rw_usbmode_sysctl_step_t steps[2];
	size_t n;

	if (failed_sysctl_out != NULL) {
		*failed_sysctl_out = NULL;
	}
	if (setter == NULL) {
		return EINVAL;
	}
	n = rw_usbmode_build_apply_plan(apple_mode, ncm_disabled_flag, steps);
	for (size_t i = 0u; i < n; i++) {
		int err = setter(steps[i].name, steps[i].value, ctx);
		if (err == 0) {
			continue;
		}
		if (steps[i].ignore_enoent && rw_usbmode_is_ncm_sysctl_ignorable_errno(err)) {
			continue;
		}
		if (failed_sysctl_out != NULL) {
			*failed_sysctl_out = steps[i].name;
		}
		return err;
	}
	return 0;
}

static inline bool
rw_usbmode_parse_i32_token(const char *s, int *out)
{
	char *endp = NULL;
	long v;

	if (s == NULL || *s == '\0' || out == NULL) {
		return false;
	}
	if (*s == ' ' || *s == '\t' || *s == '+') {
		return false;
	}
	v = strtol(s, &endp, 10);
	if (endp == s || *endp != '\0' || v < INT_MIN || v > INT_MAX) {
		return false;
	}
	*out = (int)v;
	return true;
}

static inline bool
rw_usbmode_parse_u32_token(const char *s, uint32_t *out)
{
	char *endp = NULL;
	unsigned long v;

	if (s == NULL || *s == '\0' || out == NULL) {
		return false;
	}
	if (*s < '0' || *s > '9') {
		return false;
	}
	v = strtoul(s, &endp, 10);
	if (endp == s || *endp != '\0' || v > UINT32_MAX) {
		return false;
	}
	*out = (uint32_t)v;
	return true;
}

static inline bool
rw_usbmode_parse_u64_token(const char *s, uint64_t *out)
{
	char *endp = NULL;
	unsigned long long v;

	if (s == NULL || *s == '\0' || out == NULL) {
		return false;
	}
	if (*s < '0' || *s > '9') {
		return false;
	}
	v = strtoull(s, &endp, 10);
	if (endp == s || *endp != '\0') {
		return false;
	}
	*out = (uint64_t)v;
	return true;
}

/*
 * Parse hw.nx789j_usb_mux_stats:
 *   "mode=1 apple=1 en=1 act=1 open=1 host=1 mps=512 gen=2 rx_ring=0 tx_ring=0 rx_bytes=123 tx_bytes=456 resets=1 drops=0 owner=42"
 * Note: "owner=" is optional so Wave-5/Wave-6 kernels parse identically.
 */
static inline bool
rw_usbmode_parse_stats(const char *stats, rw_usbmode_telemetry_t *out)
{
	const char *p;
	int core_matched = 0;
	bool saw_mode = false;
	bool saw_apple = false;

	if (out == NULL) {
		return false;
	}
	memset(out, 0, sizeof(*out));
	out->owner_pid = -1;
	out->apple_ncm = -1;

	if (stats == NULL || stats[0] == '\0') {
		return false;
	}

	p = stats;
	while (*p != '\0') {
		char key[32];
		char val[64];
		const char *tok_start, *tok_end, *eq;
		size_t klen, vlen;
		int iv;
		uint32_t uv;
		uint64_t u64v;

		while (*p == ' ' || *p == '\t' || *p == '\r' || *p == '\n') {
			p++;
		}
		if (*p == '\0') {
			break;
		}
		tok_start = p;
		while (*p != '\0' && *p != ' ' && *p != '\t' && *p != '\r' && *p != '\n') {
			p++;
		}
		tok_end = p;
		eq = (const char *)memchr(tok_start, '=', (size_t)(tok_end - tok_start));
		if (eq == NULL || eq == tok_start || eq + 1 >= tok_end) {
			continue;
		}
		klen = (size_t)(eq - tok_start);
		vlen = (size_t)(tok_end - (eq + 1));
		if (klen >= sizeof(key) || vlen >= sizeof(val)) {
			continue;
		}
		memcpy(key, tok_start, klen);
		key[klen] = '\0';
		memcpy(val, eq + 1, vlen);
		val[vlen] = '\0';

		if (strcmp(key, "mode") == 0 && rw_usbmode_parse_u32_token(val, &uv)) {
			out->mode = (uv != 0u) ? 1u : 0u;
			saw_mode = true;
			core_matched++;
		} else if (strcmp(key, "apple") == 0 && rw_usbmode_parse_u32_token(val, &uv)) {
			out->apple_mode = (uv != 0u);
			saw_apple = true;
			core_matched++;
		} else if (strcmp(key, "en") == 0 && rw_usbmode_parse_u32_token(val, &uv)) {
			out->enabled = (uv != 0u);
			core_matched++;
		} else if (strcmp(key, "act") == 0 && rw_usbmode_parse_u32_token(val, &uv)) {
			out->active = (uv != 0u);
			core_matched++;
		} else if (strcmp(key, "open") == 0 && rw_usbmode_parse_i32_token(val, &iv)) {
			out->open_count = iv;
			core_matched++;
		} else if (strcmp(key, "host") == 0 && rw_usbmode_parse_i32_token(val, &iv)) {
			out->host_notified = iv;
			core_matched++;
		} else if (strcmp(key, "mps") == 0 && rw_usbmode_parse_u32_token(val, &uv)) {
			out->max_packet = uv;
		} else if (strcmp(key, "gen") == 0 && rw_usbmode_parse_u32_token(val, &uv)) {
			out->generation = uv;
		} else if (strcmp(key, "rx_ring") == 0 && rw_usbmode_parse_u32_token(val, &uv)) {
			out->rx_ring = uv;
		} else if (strcmp(key, "tx_ring") == 0 && rw_usbmode_parse_u32_token(val, &uv)) {
			out->tx_ring = uv;
		} else if (strcmp(key, "rx_bytes") == 0 && rw_usbmode_parse_u64_token(val, &u64v)) {
			out->rx_bytes = u64v;
		} else if (strcmp(key, "tx_bytes") == 0 && rw_usbmode_parse_u64_token(val, &u64v)) {
			out->tx_bytes = u64v;
		} else if (strcmp(key, "resets") == 0 && rw_usbmode_parse_u64_token(val, &u64v)) {
			out->resets = u64v;
		} else if (strcmp(key, "drops") == 0 && rw_usbmode_parse_u64_token(val, &u64v)) {
			out->drops = u64v;
		} else if (strcmp(key, "owner") == 0 && rw_usbmode_parse_i32_token(val, &iv)) {
			out->owner_pid = iv;
		} else if (strcmp(key, "apple_ncm") == 0 && rw_usbmode_parse_i32_token(val, &iv)) {
			out->apple_ncm = iv;
		}
	}

	if (!saw_apple && saw_mode) {
		out->apple_mode = (out->mode == 1u);
	} else if (saw_apple && !saw_mode) {
		out->mode = out->apple_mode ? 1u : 0u;
	}
	out->valid = (saw_mode || saw_apple) && (core_matched >= 3);
	return out->valid;
}

/*
 * Strictly validate rw-usbctl mode switches: accepts ONLY "apple" (1) or "debug" (0).
 * Never accepts persist-on so rebooting always restores safe Mode 0 Debug.
 */
static inline bool
rw_usbmode_parse_cli_arg(const char *arg, int *out_mode)
{
	if (arg == NULL || out_mode == NULL) {
		return false;
	}
	if (strcmp(arg, "apple") == 0) {
		*out_mode = 1;
		return true;
	}
	if (strcmp(arg, "debug") == 0) {
		*out_mode = 0;
		return true;
	}
	return false;
}

static inline void
rw_usbmode_format_compact_value(const rw_usbmode_telemetry_t *t, bool zh, char *buf, size_t sz)
{
	if (buf == NULL || sz == 0u) {
		return;
	}
	if (t == NULL || !t->valid) {
		snprintf(buf, sz, "%s", zh ? "不可用" : "Unavailable");
		return;
	}
	if (t->apple_mode) {
		if (t->host_notified > 0) {
			snprintf(buf, sz, "%s", zh ? "Apple (Mac已连)" : "Apple (Linked)");
		} else if (t->open_count <= 0) {
			snprintf(buf, sz, "%s", zh ? "Apple (无守护)" : "Apple (No Mux)");
		} else {
			snprintf(buf, sz, "%s", zh ? "Apple USB" : "Apple USB");
		}
	} else {
		snprintf(buf, sz, "%s", zh ? "调试模式" : "Debug Mode");
	}
}

static inline void
rw_usbmode_format_expanded_subtitle(const rw_usbmode_telemetry_t *t, bool zh, char *buf, size_t sz)
{
	if (buf == NULL || sz == 0u) {
		return;
	}
	if (t == NULL || !t->valid) {
		snprintf(buf, sz, "%s", zh ? "正在读取 USB 状态…" : "Reading USB state…");
		return;
	}
	const char *mux_str;
	if (t->open_count > 0) {
		mux_str = zh ? "usbmuxd 运行中" : "usbmuxd active";
	} else {
		mux_str = zh ? "usbmuxd 未运行" : "usbmuxd stopped";
	}

	if (t->apple_mode) {
		const char *link_str;
		if (t->host_notified > 0) {
			link_str = zh ? "Mac 已连接" : "Host linked";
		} else if (t->active) {
			link_str = zh ? "USB 已枚举" : "Enumerated";
		} else {
			link_str = zh ? "等待主机" : "Waiting host";
		}
		snprintf(buf, sz, "Apple USB (05AC:12A8) · %s · %s", link_str, mux_str);
	} else {
		snprintf(buf, sz, "%s (1209:316E) · COM3/COM4 · %s",
		    zh ? "调试模式" : "Debug Mode", mux_str);
	}
}

static inline void
rw_usbmode_format_ctl_status(int cur_mode, int apple_ncm, const char *stats, char *buf, size_t sz)
{
	if (buf == NULL || sz == 0u) {
		return;
	}
	const char *mode_name = (cur_mode == 1) ? "apple" : "debug";
	const char *stats_str = (stats != NULL && stats[0] != '\0') ? stats : "unavailable";
	if (apple_ncm >= 0) {
		snprintf(buf, sz, "mode=%s (%d) apple_ncm=%d\n%s\n",
		    mode_name, cur_mode, apple_ncm, stats_str);
	} else {
		snprintf(buf, sz, "mode=%s (%d)\n%s\n",
		    mode_name, cur_mode, stats_str);
	}
}

#ifdef __cplusplus
}
#endif

#endif /* RW_USBMODE_CORE_H */
