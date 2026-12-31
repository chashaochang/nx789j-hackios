/*
 * rw_gamectl.c -- Strictly-allowlisted setuid-root helper & CLI for NX789J
 * unified RedMagicControl (CPU/GPU scene + Auto Fan + 3-Zone AW22127 RGB + persistence).
 *
 * Links ONLY /usr/lib/libSystem.B.dylib (ZERO PrivateFrameworks).
 * NEVER touches hw.nx789j_usb_mode.
 */
#include <errno.h>
#include <fcntl.h>
#include <notify.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <unistd.h>

#include "rw_control_core.h"
#include "rw_gamespace_core.h"

static int
write_int_sysctl(const char *name, int val)
{
	if (strcmp(name, "hw.nx789j_usb_mode") == 0) {
		return EPERM;
	}
	if (sysctlbyname(name, NULL, NULL, &val, sizeof(val)) != 0) {
		return errno != 0 ? errno : EIO;
	}
	return 0;
}

static int
write_int_sysctl_best_effort(const char *name, int val)
{
	int rc = write_int_sysctl(name, val);
	if (rc == ENOENT || rc == ENXIO) {
		return 0;
	}
	return rc;
}

static bool
read_str_sysctl(const char *name, char *buf, size_t sz)
{
	size_t len;
	if (buf == NULL || sz < 2) return false;
	len = sz - 1;
	if (sysctlbyname(name, buf, &len, NULL, 0) != 0) {
		buf[0] = '\0';
		return false;
	}
	buf[len < sz ? len : sz - 1] = '\0';
	return true;
}

static void
load_cfg(rw_control_cfg_t *cfg)
{
	char buf[1024];
	int fd;
	ssize_t n;

	rw_control_cfg_defaults(cfg);
	fd = open(RW_CONTROL_CONF_PATH, O_RDONLY);
	if (fd < 0) {
		return;
	}
	n = read(fd, buf, sizeof(buf) - 1);
	close(fd);
	if (n <= 0) {
		return;
	}
	buf[n] = '\0';
	(void)rw_control_cfg_parse(buf, cfg);
}

static int
write_file_atomic(const char *path, const char *buf, size_t len)
{
	char tmp_path[192];
	int fd;
	size_t off = 0;

	(void)mkdir(RW_CONTROL_CONF_DIR, 0755);
	snprintf(tmp_path, sizeof(tmp_path), "%s.tmp.%ld", path, (long)getpid());
	fd = open(tmp_path, O_WRONLY | O_CREAT | O_TRUNC, 0644);
	if (fd < 0) {
		return errno ? errno : EIO;
	}
	while (off < len) {
		ssize_t w = write(fd, buf + off, len - off);
		if (w < 0) {
			if (errno == EINTR) continue;
			int e = errno ? errno : EIO;
			close(fd);
			unlink(tmp_path);
			return e;
		}
		off += (size_t)w;
	}
	(void)fsync(fd);
	close(fd);
	(void)chmod(tmp_path, 0644);
	if (rename(tmp_path, path) != 0) {
		int e = errno ? errno : EIO;
		unlink(tmp_path);
		return e;
	}
	return 0;
}

static int
save_cfg_to_path(const char *path, const rw_control_cfg_t *cfg)
{
	char buf[1024];
	int len = rw_control_cfg_format(cfg, buf, sizeof(buf));
	if (len <= 0 || (size_t)len >= sizeof(buf)) {
		return EINVAL;
	}
	return write_file_atomic(path, buf, (size_t)len);
}

static void
load_cfg_from_path(const char *path, rw_control_cfg_t *cfg)
{
	char buf[1024];
	int fd;
	ssize_t n;

	rw_control_cfg_defaults(cfg);
	fd = open(path, O_RDONLY);
	if (fd < 0) {
		return;
	}
	n = read(fd, buf, sizeof(buf) - 1);
	close(fd);
	if (n <= 0) {
		return;
	}
	buf[n] = '\0';
	(void)rw_control_cfg_parse(buf, cfg);
}

static int
save_cfg(const rw_control_cfg_t *cfg)
{
	return save_cfg_to_path(RW_CONTROL_CONF_PATH, cfg);
}

static void
load_gs_cfg(rw_gs_cfg_t *gs)
{
	char buf[8192];
	int fd;
	ssize_t n;

	fd = open(RW_GAMESPACE_CONF_PATH, O_RDONLY);
	if (fd < 0) {
		if (errno == ENOENT) {
			rw_gs_cfg_defaults(gs);
		} else {
			rw_gs_cfg_empty(gs);
		}
		return;
	}
	n = read(fd, buf, sizeof(buf) - 1);
	close(fd);
	if (n <= 0) {
		rw_gs_cfg_empty(gs);
		return;
	}
	buf[n] = '\0';
	if (!rw_gs_cfg_parse(buf, gs)) {
		rw_gs_cfg_defaults(gs);
	}
}

static int
save_gs_cfg(const rw_gs_cfg_t *gs)
{
	char buf[8192];
	int len = rw_gs_cfg_format(gs, buf, sizeof(buf));
	if (len <= 0 || (size_t)len >= sizeof(buf)) {
		return EINVAL;
	}
	return write_file_atomic(RW_GAMESPACE_CONF_PATH, buf, (size_t)len);
}

static void
load_gs_active(rw_gs_active_t *st)
{
	char buf[512];
	int fd;
	ssize_t n;

	memset(st, 0, sizeof(*st));
	fd = open(RW_GAMESPACE_ACTIVE_PATH, O_RDONLY);
	if (fd < 0) {
		return;
	}
	n = read(fd, buf, sizeof(buf) - 1);
	close(fd);
	if (n <= 0) {
		return;
	}
	buf[n] = '\0';
	(void)rw_gs_active_parse(buf, st);
}

static int
save_gs_active(const rw_gs_active_t *st)
{
	char buf[512];
	int len = rw_gs_active_format(st, buf, sizeof(buf));
	if (len <= 0 || (size_t)len >= sizeof(buf)) {
		return EINVAL;
	}
	return write_file_atomic(RW_GAMESPACE_ACTIVE_PATH, buf, (size_t)len);
}

static void
clear_gs_active(void)
{
	(void)unlink(RW_GAMESPACE_ACTIVE_PATH);
}

static int
apply_perf_hw(rw_perf_mode_t mode, bool in_game);
static int
apply_fan_hw(rw_fan_policy_t pol, int manual_duty);
static int
apply_rgb_hw(const rw_control_cfg_t *cfg);

static bool
is_lowpower_active(void)
{
	char buf[16];
	struct stat st;
	int fd = open(RW_LOWPOWER_ACTIVE_PATH, O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
	if (fd < 0) {
		return false;
	}
	bool active = false;
	if (fstat(fd, &st) == 0 && S_ISREG(st.st_mode)) {
		ssize_t n = read(fd, buf, sizeof(buf) - 1);
		if (n > 0 && buf[0] == '1') {
			active = true;
		}
	}
	close(fd);
	return active;
}

static void
snapshot_global_trigger_map_if_needed(void)
{
	struct stat st;
	char mbuf[64] = {0};
	uint32_t lx = 0, ly = 0, rx = 0, ry = 0;

	if (stat(RW_GS_SAVED_TRIG_MAP_PATH, &st) == 0) {
		return;
	}
	if (!read_str_sysctl("hw.nx789j_triggers_map", mbuf, sizeof(mbuf))) {
		return;
	}
	size_t len = strlen(mbuf);
	while (len > 0u && (mbuf[len - 1u] == '\n' || mbuf[len - 1u] == '\r' || mbuf[len - 1u] == ' ')) {
		mbuf[--len] = '\0';
	}
	if (!rw_gs_trig_parse_map_str(mbuf, &lx, &ly, &rx, &ry)) {
		return;
	}
	char out[64];
	int n = snprintf(out, sizeof(out), "%u,%u,%u,%u\n", lx, ly, rx, ry);
	if (n > 0 && (size_t)n < sizeof(out)) {
		(void)write_file_atomic(RW_GS_SAVED_TRIG_MAP_PATH, out, (size_t)n);
	}
}

static void
restore_saved_trigger_map(void)
{
	char mbuf[64] = {0};
	uint32_t lx = 0, ly = 0, rx = 0, ry = 0;
	int fd = open(RW_GS_SAVED_TRIG_MAP_PATH, O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
	if (fd < 0) {
		return;
	}
	ssize_t n = read(fd, mbuf, sizeof(mbuf) - 1u);
	close(fd);
	if (n > 0) {
		mbuf[n] = '\0';
		size_t len = strlen(mbuf);
		while (len > 0u && (mbuf[len - 1u] == '\n' || mbuf[len - 1u] == '\r' || mbuf[len - 1u] == ' ')) {
			mbuf[--len] = '\0';
		}
		if (rw_gs_trig_parse_map_str(mbuf, &lx, &ly, &rx, &ry)) {
			char out[64];
			int on = snprintf(out, sizeof(out), "%u,%u,%u,%u", lx, ly, rx, ry);
			if (on > 0 && (size_t)on < sizeof(out)) {
				(void)sysctlbyname("hw.nx789j_triggers_map", NULL, NULL,
				    out, (size_t)on + 1u);
			}
		}
	}
	(void)unlink(RW_GS_SAVED_TRIG_MAP_PATH);
}

static int
apply_daily_restore_hw(const rw_control_cfg_t *daily)
{
	rw_perf_mode_t eff_mode = rw_ctrl_resolve_daily_perf_mode(
	    (rw_perf_mode_t)daily->perf_mode, is_lowpower_active());
	int rc = apply_perf_hw(eff_mode, false);
	if (rc != 0) return rc;
	(void)apply_fan_hw((rw_fan_policy_t)daily->fan_policy, daily->fan_manual_duty);
	(void)apply_rgb_hw(daily);
	(void)write_int_sysctl_best_effort("hw.nx789j_triggers_enable", 0);
	restore_saved_trigger_map();
	return 0;
}

static int
apply_game_entry_hw(const rw_control_cfg_t *daily, const rw_gs_game_t *game)
{
	rw_control_cfg_t eff;
	rw_gs_active_t st;
	int rc;

	rw_gs_resolve_effective_cfg(daily, game, &eff);
	rc = apply_perf_hw((rw_perf_mode_t)eff.perf_mode, true);
	if (rc != 0) return rc;
	(void)apply_fan_hw((rw_fan_policy_t)eff.fan_policy, eff.fan_manual_duty);
	(void)apply_rgb_hw(&eff);
	if (game->trig_mode == 0) {
		restore_saved_trigger_map();
		(void)write_int_sysctl_best_effort("hw.nx789j_triggers_enable", 0);
	} else if (game->trig_mode == 1) {
		snapshot_global_trigger_map_if_needed();
		char mbuf[64];
		int mn = snprintf(mbuf, sizeof(mbuf), "%u,%u,%u,%u",
		    game->trig_lx, game->trig_ly, game->trig_rx, game->trig_ry);
		if (mn > 0 && (size_t)mn < sizeof(mbuf)) {
			(void)sysctlbyname("hw.nx789j_triggers_map", NULL, NULL,
			    mbuf, (size_t)mn + 1u);
		}
		(void)write_int_sysctl_best_effort("hw.nx789j_triggers_enable", 1);
	} else {
		restore_saved_trigger_map();
		(void)write_int_sysctl_best_effort("hw.nx789j_triggers_enable", 1);
	}

	memset(&st, 0, sizeof(st));
	st.active = 1;
	snprintf(st.bundle_id, sizeof(st.bundle_id), "%s", game->bundle_id);
	st.perf_mode = eff.perf_mode;
	st.fan_policy = eff.fan_policy;
	st.fan_duty = eff.fan_manual_duty;
	st.rgb_mode = eff.rgb_mode;
	st.fs_mode = game->fs_mode;
	st.fs_margin_pt = game->fs_margin_pt;
	(void)save_gs_active(&st);
	return 0;
}

static int
apply_perf_hw(rw_perf_mode_t mode, bool in_game)
{
	int prof = 1, pb = 1, gpu_min = 0;
	int gov_eff = 1, bslumb = 2;
	int perf_cap = 0, prime_cap = 0;
	int gpu_max = 0, prime_turbo = 1, ddr_peak = 0x3fff;
	int rc;

	rw_control_scene_profile_params(mode, in_game,
	    &prof, &pb, &gpu_min, &gov_eff, &bslumb,
	    &perf_cap, &prime_cap, &gpu_max, &prime_turbo, &ddr_peak);
	rc = write_int_sysctl("hw.nx789j_cpu_profile", prof);
	if (rc != 0) {
		fprintf(stderr, "rw-gamectl: cpu_profile=%d failed: %s\n", prof, strerror(rc));
		return rc;
	}
	(void)write_int_sysctl("hw.nx789j_cpu_max_khz", perf_cap);
	(void)write_int_sysctl("hw.nx789j_prime_max_khz", prime_cap);
	(void)write_int_sysctl("hw.nx789j_prime_bias", pb);
	(void)write_int_sysctl("hw.nx789j_prime_turbo", prime_turbo);
	(void)write_int_sysctl("hw.nx789j_ddr_peak_ib", ddr_peak);
	(void)write_int_sysctl("hw.nx789j_gov_eff", gov_eff);
	(void)write_int_sysctl("hw.nx789j_gpu_bright_slumber", bslumb);
	(void)write_int_sysctl("hw.nx789j_gpu_lock_mhz", 0);
	(void)write_int_sysctl("hw.nx789j_gpu_max_mhz", gpu_max);
	rc = write_int_sysctl("hw.nx789j_gpu_min_mhz", gpu_min);
	if (rc != 0) {
		fprintf(stderr, "rw-gamectl: gpu_min_mhz=%d failed: %s\n", gpu_min, strerror(rc));
		return rc;
	}
	return 0;
}

static int
apply_fan_hw(rw_fan_policy_t pol, int manual_duty)
{
	int rc = 0;
	manual_duty = rw_ctrl_clamp_int(manual_duty, RW_FAN_DUTY_MIN_RUN, RW_FAN_DUTY_MAX);
	switch (pol) {
	case RW_FAN_POLICY_OFF:
		rc = write_int_sysctl("hw.nx789j_fan_auto", 0);
		if (rc == 0) rc = write_int_sysctl("hw.nx789j_fan_duty", 0);
		break;
	case RW_FAN_POLICY_QUIET:
		rc = write_int_sysctl("hw.nx789j_fan_duty", 0);
		if (rc == 0) rc = write_int_sysctl("hw.nx789j_fan_auto", 1);
		break;
	case RW_FAN_POLICY_AUTO:
		rc = write_int_sysctl("hw.nx789j_fan_duty", 0);
		if (rc == 0) rc = write_int_sysctl("hw.nx789j_fan_auto", 2);
		break;
	case RW_FAN_POLICY_MANUAL:
		rc = write_int_sysctl("hw.nx789j_fan_auto", 0);
		if (rc == 0) rc = write_int_sysctl("hw.nx789j_fan_duty", manual_duty);
		break;
	}
	if (rc != 0) {
		fprintf(stderr, "rw-gamectl: fan policy=%d duty=%d failed: %s\n", (int)pol, manual_duty, strerror(rc));
	}
	return rc;
}

static int
apply_rgb_hw(const rw_control_cfg_t *cfg)
{
	int rc;
	(void)write_int_sysctl("hw.nx789j_rgb_color", (int)(cfg->rgb_color & 0x00FFFFFFu));
	(void)write_int_sysctl("hw.nx789j_rgb_brightness", rw_ctrl_clamp_int(cfg->rgb_bright, 0, 255));
	(void)write_int_sysctl("hw.nx789j_rgb_zones", rw_ctrl_clamp_int(cfg->rgb_zones, 0, RW_RGB_ZONE_ALL));
	(void)write_int_sysctl("hw.nx789j_rgb_imax", rw_ctrl_clamp_int(cfg->rgb_imax, 0, RW_RGB_IMAX_MAX));
	rc = write_int_sysctl("hw.nx789j_rgb_mode", rw_ctrl_clamp_int(cfg->rgb_mode, 0, 5));
	if (rc != 0 && rc != ENXIO) {
		fprintf(stderr, "rw-gamectl: rgb mode=%d failed: %s\n", cfg->rgb_mode, strerror(rc));
		return rc;
	}
	return 0;
}

static void
notify_all(bool perf, bool fan, bool rgb)
{
	if (perf) (void)notify_post(RW_NOTIFY_PERF);
	if (fan)  (void)notify_post(RW_NOTIFY_FAN);
	if (rgb)  (void)notify_post(RW_NOTIFY_RGB);
	(void)notify_post(RW_NOTIFY_GAMECTL);
}

static int
elevate_root(void)
{
	if (geteuid() == 0 && setuid(0) != 0) {
		fprintf(stderr, "rw-gamectl: setuid(0) failed: %s\n", strerror(errno));
		return 1;
	}
	if (getuid() != 0) {
		if (setuid(0) != 0) {
			fprintf(stderr, "rw-gamectl: root required (%s)\n", strerror(errno));
			return 1;
		}
	}
	return 0;
}

static int
cmd_status(void)
{
	rw_control_cfg_t cfg;
	rw_control_telem_t t;
	char buf[1024];

	load_cfg(&cfg);
	memset(&t, 0, sizeof(t));
	t.soc_dc = -2730;
	t.batt_dc = -2730;
	t.fan_batt_dc = -2730;
	t.fan_soc_dc = -2730;
	t.fan_batt_soc = -1;

	if (read_str_sysctl("hw.nx789j_cpu_stats", buf, sizeof(buf))) {
		(void)rw_control_parse_cpu_stats(buf, &t);
	}
	if (read_str_sysctl("hw.nx789j_gpu_stats", buf, sizeof(buf))) {
		(void)rw_control_parse_gpu_stats(buf, &t);
	}
	if (read_str_sysctl("hw.nx789j_fan_stats", buf, sizeof(buf))) {
		(void)rw_control_parse_fan_stats(buf, &t);
	}
	if (read_str_sysctl("hw.nx789j_rgb_stats", buf, sizeof(buf))) {
		(void)rw_control_parse_rgb_stats(buf, &t);
	}

	printf("scene=%s cpu_profile=%d perf_khz=%d/%d prime_khz=%d/%d gpu=%d/%d(min=%d) "
	    "soc_dc=%d batt_dc=%d batt_soc=%d fan_pol=%s fan_duty=%d fan_rpm=%u "
	    "rgb_mode=%d rgb_color=0x%06x rgb_bright=%d rgb_zones=%d rgb_imax=%d rgb_active=%u rgb_errs=%u "
	    "link_fan=%d link_rgb=%d diablo_fan_max=%d boot_restore=%d boot_safe_perf=%d\n",
	    rw_control_scene_cli_name((rw_perf_mode_t)cfg.perf_mode),
	    t.cpu_profile, t.perf_cur_khz, t.perf_max_khz, t.prime_cur_khz, t.prime_max_khz,
	    t.gpu_cur_mhz, t.gpu_max_mhz, t.gpu_min_mhz,
	    t.soc_dc, t.fan_valid ? t.fan_batt_dc : t.batt_dc, t.fan_batt_soc,
	    rw_control_fan_policy_cli_name(rw_control_classify_live_fan(&t)),
	    t.fan_duty, t.fan_rpm,
	    t.rgb_mode, (unsigned)t.rgb_color, t.rgb_bright, t.rgb_zones, t.rgb_imax,
	    t.rgb_active ? 1u : 0u, t.rgb_errs,
	    cfg.link_fan, cfg.link_rgb, cfg.diablo_fan_max, cfg.boot_restore, cfg.boot_safe_perf);
	return 0;
}

static void
usage(void)
{
	fprintf(stderr,
	    "usage:\n"
	    "  rw-gamectl status\n"
	    "  rw-gamectl scene <eco|balanced|rise|diablo>\n"
	    "  rw-gamectl fan <off|quiet|auto|manual> [35..100]\n"
	    "  rw-gamectl rgb <mode:0..5> <hex:RRGGBB> <bright:0..255> <zones:0..7> <imax:0..12>\n"
	    "  rw-gamectl opt <link_fan|link_rgb|diablo_fan_max|boot_restore|boot_safe_perf> <0|1>\n"
	    "  rw-gamectl gs-status\n"
	    "  rw-gamectl gs-enter <bundle_id>\n"
	    "  rw-gamectl gs-exit\n"
	    "  rw-gamectl gs-opt <enabled|auto_restore> <0|1>\n"
	    "  rw-gamectl gs-set <bundle_id> <name> <en:0|1> <perf:-1..3> <fan:-1..3> <duty:35..100> <rgb:-1..5> <fs:0..2> <margin:0..24> [trig_mode:-1..1 lx ly rx ry]\n"
	    "  rw-gamectl gs-del <bundle_id>\n"
	    "  rw-gamectl slider-mode <0|1>\n"
	    "  rw-gamectl bypass <0|1|2>\n"
	    "  rw-gamectl lowlat <0=off|1=force|2=auto>\n"
	    "  rw-gamectl hz <60|90|120>\n"
	    "  rw-gamectl hbm <0|1|2>\n"
	    "  rw-gamectl limit-soc <0|50..100>\n"
	    "  rw-gamectl game-pace <0|1>\n"
	    "  rw-gamectl acl <0|1>\n"
	    "  rw-gamectl triggers-status\n"
	    "  rw-gamectl triggers-enable <0|1>\n"
	    "  rw-gamectl triggers-map <lx,ly,rx,ry>\n"
	    "  rw-gamectl triggers-aot\n"
	    "  rw-gamectl dock-status\n"
	    "  rw-gamectl lobby-enter\n"
	    "  rw-gamectl lobby-exit\n"
	    "  rw-gamectl lowpower <0|1>\n"
	    "  rw-gamectl apply\n"
	    "  rw-gamectl restore\n");
}

int
main(int argc, char **argv)
{
	rw_control_cfg_t cfg;

	if (argc < 2) {
		usage();
		return 2;
	}
	if (strcmp(argv[1], "status") == 0 && argc == 2) {
		return cmd_status();
	}
	if (strcmp(argv[1], "restore") == 0 && argc == 2) {
		struct stat st;
		rw_control_cfg_t eff;
		bool should_apply = false;

		if (stat(RW_CONTROL_DISABLE_SENTINEL, &st) == 0) {
			return 0;
		}
		if (elevate_root() != 0) return 1;
		clear_gs_active();
		{
			rw_gs_cfg_t gs_boot;
			load_gs_cfg(&gs_boot);
			(void)write_int_sysctl_best_effort("hw.nx789j_slider_mode", gs_boot.slider_mode);
		}
		load_cfg(&cfg);
		rw_control_resolve_boot_cfg(&cfg, &eff, &should_apply);
		if (!should_apply) {
			return 0;
		}
		if (apply_perf_hw(rw_ctrl_resolve_daily_perf_mode(
		        (rw_perf_mode_t)eff.perf_mode, is_lowpower_active()), false) != 0) return 1;
		(void)apply_fan_hw((rw_fan_policy_t)eff.fan_policy, eff.fan_manual_duty);
		(void)apply_rgb_hw(&eff);
		notify_all(true, true, true);
		return 0;
	}
	if (strcmp(argv[1], "apply") == 0 && argc == 2) {
		if (elevate_root() != 0) return 1;
		load_cfg(&cfg);
		if (apply_perf_hw(rw_ctrl_resolve_daily_perf_mode(
		        (rw_perf_mode_t)cfg.perf_mode, is_lowpower_active()), false) != 0) return 1;
		if (apply_fan_hw((rw_fan_policy_t)cfg.fan_policy, cfg.fan_manual_duty) != 0) return 1;
		(void)apply_rgb_hw(&cfg);
		notify_all(true, true, true);
		return 0;
	}
	if (strcmp(argv[1], "scene") == 0 && argc == 3) {
		rw_perf_mode_t mode;
		if (!rw_control_parse_scene(argv[2], &mode)) {
			fprintf(stderr, "rw-gamectl: invalid scene '%s'\n", argv[2]);
			return 2;
		}
		if (elevate_root() != 0) return 1;
		load_cfg(&cfg);
		rw_control_apply_scene_preset(&cfg, mode);
		int rc = save_cfg(&cfg);
		if (rc != 0) fprintf(stderr, "rw-gamectl: warn save_cfg: %s\n", strerror(rc));
		if (apply_perf_hw((rw_perf_mode_t)cfg.perf_mode, false) != 0) return 1;
		if (cfg.link_fan) (void)apply_fan_hw((rw_fan_policy_t)cfg.fan_policy, cfg.fan_manual_duty);
		if (cfg.link_rgb) (void)apply_rgb_hw(&cfg);
		notify_all(true, cfg.link_fan != 0, cfg.link_rgb != 0);
		return 0;
	}
	if (strcmp(argv[1], "fan") == 0 && (argc == 3 || argc == 4)) {
		rw_fan_policy_t pol;
		int duty = 75;
		load_cfg(&cfg);
		duty = cfg.fan_manual_duty;
		if (strcmp(argv[2], "off") == 0 && argc == 3) {
			pol = RW_FAN_POLICY_OFF;
		} else if (strcmp(argv[2], "quiet") == 0 && argc == 3) {
			pol = RW_FAN_POLICY_QUIET;
		} else if (strcmp(argv[2], "auto") == 0 && argc == 3) {
			pol = RW_FAN_POLICY_AUTO;
		} else if (strcmp(argv[2], "manual") == 0 && argc == 4) {
			if (!rw_ctrl_parse_i32(argv[3], &duty) || duty < RW_FAN_DUTY_MIN_RUN || duty > RW_FAN_DUTY_MAX) {
				fprintf(stderr, "rw-gamectl: fan manual duty must be 35..100\n");
				return 2;
			}
			pol = RW_FAN_POLICY_MANUAL;
		} else {
			usage();
			return 2;
		}
		if (elevate_root() != 0) return 1;
		cfg.fan_policy = (int)pol;
		if (pol == RW_FAN_POLICY_MANUAL) {
			cfg.fan_manual_duty = duty;
		}
		(void)save_cfg(&cfg);
		if (apply_fan_hw(pol, cfg.fan_manual_duty) != 0) return 1;
		notify_all(false, true, false);
		return 0;
	}
	if (strcmp(argv[1], "rgb") == 0 && argc == 7) {
		int mode = 0, bright = 0, zones = 0, imax = 0;
		uint32_t color = 0;
		if (!rw_ctrl_parse_i32(argv[2], &mode) || mode < 0 || mode > 5 ||
		    !rw_ctrl_parse_hex_u32(argv[3], &color) || color > 0x00FFFFFFu ||
		    !rw_ctrl_parse_i32(argv[4], &bright) || bright < 0 || bright > 255 ||
		    !rw_ctrl_parse_i32(argv[5], &zones) || zones < 0 || zones > RW_RGB_ZONE_ALL ||
		    !rw_ctrl_parse_i32(argv[6], &imax) || imax < 0 || imax > RW_RGB_IMAX_MAX) {
			fprintf(stderr, "rw-gamectl: invalid rgb arguments\n");
			return 2;
		}
		if (elevate_root() != 0) return 1;
		load_cfg(&cfg);
		cfg.rgb_mode = mode;
		cfg.rgb_color = color;
		cfg.rgb_bright = bright;
		cfg.rgb_zones = zones;
		cfg.rgb_imax = imax;
		(void)save_cfg(&cfg);
		if (apply_rgb_hw(&cfg) != 0) return 1;
		notify_all(false, false, true);
		return 0;
	}
	if (strcmp(argv[1], "opt") == 0 && argc == 4) {
		int v = 0;
		bool fan_changed = false;
		if (!rw_ctrl_parse_i32(argv[3], &v) || (v != 0 && v != 1)) {
			fprintf(stderr, "rw-gamectl: opt value must be 0 or 1\n");
			return 2;
		}
		if (elevate_root() != 0) return 1;
		load_cfg(&cfg);
		if (strcmp(argv[2], "link_fan") == 0) {
			cfg.link_fan = v;
		} else if (strcmp(argv[2], "link_rgb") == 0) {
			cfg.link_rgb = v;
		} else if (strcmp(argv[2], "diablo_fan_max") == 0) {
			cfg.diablo_fan_max = v;
			if (cfg.perf_mode == RW_PERF_DIABLO && cfg.link_fan) {
				if (v) {
					cfg.fan_policy = RW_FAN_POLICY_MANUAL;
					cfg.fan_manual_duty = 100;
				} else {
					cfg.fan_policy = RW_FAN_POLICY_AUTO;
				}
				fan_changed = true;
			}
		} else if (strcmp(argv[2], "boot_restore") == 0) {
			cfg.boot_restore = v;
		} else if (strcmp(argv[2], "boot_safe_perf") == 0) {
			cfg.boot_safe_perf = v;
		} else {
			fprintf(stderr, "rw-gamectl: unknown opt '%s'\n", argv[2]);
			return 2;
		}
		(void)save_cfg(&cfg);
		if (fan_changed) {
			(void)apply_fan_hw((rw_fan_policy_t)cfg.fan_policy, cfg.fan_manual_duty);
		}
		notify_all(false, fan_changed, false);
		return 0;
	}
	if (strcmp(argv[1], "gs-status") == 0 && argc == 2) {
		rw_gs_cfg_t gs;
		rw_gs_active_t act;
		load_gs_cfg(&gs);
		load_gs_active(&act);
		printf("enabled=%d auto_restore=%d slider_mode=%d active=%d active_bid=%s count=%zu\n",
		    gs.enabled, gs.auto_restore, gs.slider_mode, act.active,
		    act.active ? act.bundle_id : "-", gs.count);
		for (size_t i = 0u; i < gs.count && i < RW_GS_MAX_GAMES; i++) {
			const rw_gs_game_t *g = &gs.games[i];
			if (g->trig_mode != -1) {
				printf("game=%s|%s|%d|%d|%d|%d|%d|%d|%d|%d|%u|%u|%u|%u\n",
				    g->bundle_id, g->display_name, g->enabled,
				    g->perf_mode, g->fan_policy, g->fan_duty,
				    g->rgb_mode, g->fs_mode, g->fs_margin_pt,
				    g->trig_mode, g->trig_lx, g->trig_ly, g->trig_rx, g->trig_ry);
			} else {
				printf("game=%s|%s|%d|%d|%d|%d|%d|%d|%d\n",
				    g->bundle_id, g->display_name, g->enabled,
				    g->perf_mode, g->fan_policy, g->fan_duty,
				    g->rgb_mode, g->fs_mode, g->fs_margin_pt);
			}
		}
		return 0;
	}
	if (strcmp(argv[1], "dock-status") == 0 && argc == 2) {
		rw_gs_cfg_t gs;
		rw_gs_dock_telem_t d;
		char buf[1024];

		load_gs_cfg(&gs);
		rw_gs_dock_init(&d);
		if (read_str_sysctl("hw.nx789j_chg_ctrl_stats", buf, sizeof(buf))) {
			(void)rw_gs_parse_chg_stats(buf, &d);
		}
		if (read_str_sysctl("hw.nx789j_audio_w63_stats", buf, sizeof(buf))) {
			(void)rw_gs_parse_audio_w63_stats(buf, &d);
		}
		if (read_str_sysctl("hw.nx789j_disp_w65_stats", buf, sizeof(buf))) {
			(void)rw_gs_parse_disp_w65_stats(buf, &d);
		}
		if (read_str_sysctl("hw.nx789j_therm_w66_stats", buf, sizeof(buf))) {
			(void)rw_gs_parse_therm_w66_stats(buf, &d);
		}
		if (read_str_sysctl("hw.nx789j_game_pace_stats", buf, sizeof(buf))) {
			(void)rw_gs_parse_game_pace_w73_stats(buf, &d);
		}
		printf("slider_mode=%d bypass_mode=%d bypass_active=%d limit_soc=%d fcc_ma=%d "
		    "lowlat_mode=%d lowlat_act=%d hz=%d hbm_mode=%d hbm_act=%d "
		    "therm_smooth=%d therm_tier=%d batt_dc=%d soc_dc=%d gpu_dc=%d "
		    "game_pace=%d gp_band=%d gp_cap_mhz=%d gp_ddr_saved=%llu\n",
		    gs.slider_mode, d.bypass_mode, d.bypass_active, d.limit_soc, d.fcc_live_ma,
		    d.lowlat_mode, d.lowlat_active, d.panel_hz, d.panel_hbm, d.hbm_active,
		    d.therm_smooth, d.therm_tier, d.therm_batt_dc, d.therm_soc_dc, d.therm_gpu_dc,
		    d.game_pace_en, d.game_pace_band, d.game_pace_cap_mhz,
		    (unsigned long long)d.game_pace_ddr_saved);
		return 0;
	}
	if (strcmp(argv[1], "slider-mode") == 0 && argc == 3) {
		rw_gs_cfg_t gs;
		int v = 0;
		if (!rw_ctrl_parse_i32(argv[2], &v) || !rw_gs_valid_slider_mode(v)) {
			fprintf(stderr, "rw-gamectl: slider-mode must be 0 or 1\n");
			return 2;
		}
		if (elevate_root() != 0) return 1;
		load_gs_cfg(&gs);
		gs.slider_mode = v;
		int rc = save_gs_cfg(&gs);
		if (rc != 0) {
			fprintf(stderr, "rw-gamectl: save_gs_cfg failed: %s\n", strerror(rc));
			return 1;
		}
		(void)write_int_sysctl_best_effort("hw.nx789j_slider_mode", v);
		(void)notify_post(RW_NOTIFY_GAMESPACE);
		(void)notify_post(RW_NOTIFY_GAMECTL);
		return 0;
	}
	if (strcmp(argv[1], "bypass") == 0 && argc == 3) {
		int v = 0;
		if (!rw_ctrl_parse_i32(argv[2], &v) || !rw_gs_valid_bypass(v)) {
			fprintf(stderr, "rw-gamectl: bypass must be 0, 1, or 2\n");
			return 2;
		}
		if (elevate_root() != 0) return 1;
		int rc = write_int_sysctl("hw.nx789j_chg_bypass", v);
		if (rc != 0) {
			fprintf(stderr, "rw-gamectl: bypass=%d failed: %s\n", v, strerror(rc));
			return 1;
		}
		(void)notify_post(RW_NOTIFY_GAMECTL);
		return 0;
	}
	if (strcmp(argv[1], "lowlat") == 0 && argc == 3) {
		int v = 0;
		if (!rw_ctrl_parse_i32(argv[2], &v) || !rw_gs_valid_lowlat(v)) {
			fprintf(stderr, "rw-gamectl: lowlat must be 0(off), 1(force), or 2(auto)\n");
			return 2;
		}
		if (elevate_root() != 0) return 1;
		int rc = write_int_sysctl("hw.nx789j_audio_lowlat", v);
		if (rc != 0) {
			fprintf(stderr, "rw-gamectl: lowlat=%d failed: %s\n", v, strerror(rc));
			return 1;
		}
		(void)notify_post(RW_NOTIFY_GAMECTL);
		return 0;
	}
	if (strcmp(argv[1], "hz") == 0 && argc == 3) {
		int v = 0;
		if (!rw_ctrl_parse_i32(argv[2], &v) || !rw_gs_valid_hz(v)) {
			fprintf(stderr, "rw-gamectl: hz must be 60, 90, or 120\n");
			return 2;
		}
		if (elevate_root() != 0) return 1;
		int rc = write_int_sysctl("hw.nx789j_panel_hz", v);
		if (rc != 0) {
			fprintf(stderr, "rw-gamectl: hz=%d failed: %s\n", v, strerror(rc));
			return 1;
		}
		(void)notify_post(RW_NOTIFY_GAMECTL);
		return 0;
	}
	if (strcmp(argv[1], "hbm") == 0 && argc == 3) {
		int v = 0;
		if (!rw_ctrl_parse_i32(argv[2], &v) || !rw_gs_valid_hbm(v)) {
			fprintf(stderr, "rw-gamectl: hbm must be 0, 1, or 2\n");
			return 2;
		}
		if (elevate_root() != 0) return 1;
		int rc = write_int_sysctl("hw.nx789j_panel_hbm", v);
		if (rc != 0) {
			fprintf(stderr, "rw-gamectl: hbm=%d failed: %s\n", v, strerror(rc));
			return 1;
		}
		(void)notify_post(RW_NOTIFY_GAMECTL);
		return 0;
	}
	if (strcmp(argv[1], "limit-soc") == 0 && argc == 3) {
		int v = 0;
		if (!rw_ctrl_parse_i32(argv[2], &v) || !rw_gs_valid_limit_soc(v)) {
			fprintf(stderr, "rw-gamectl: limit-soc must be 0 or 50..100\n");
			return 2;
		}
		if (elevate_root() != 0) return 1;
		int rc = write_int_sysctl("hw.nx789j_chg_limit_soc", v);
		if (rc != 0) {
			fprintf(stderr, "rw-gamectl: limit-soc=%d failed: %s\n", v, strerror(rc));
			return 1;
		}
		(void)notify_post(RW_NOTIFY_GAMECTL);
		return 0;
	}
	if (strcmp(argv[1], "game-pace") == 0 && argc == 3) {
		int v = 0;
		if (!rw_ctrl_parse_i32(argv[2], &v) || !rw_gs_valid_game_pace(v)) {
			fprintf(stderr, "rw-gamectl: game-pace must be 0 or 1\n");
			return 2;
		}
		if (elevate_root() != 0) return 1;
		int rc = write_int_sysctl("hw.nx789j_game_pace", v);
		if (rc != 0) {
			fprintf(stderr, "rw-gamectl: game-pace=%d failed: %s\n", v, strerror(rc));
			return 1;
		}
		(void)notify_post(RW_NOTIFY_GAMECTL);
		return 0;
	}
	if (strcmp(argv[1], "lobby-enter") == 0 && argc == 2) {
		struct stat st;
		rw_control_cfg_t eff;

		if (stat(RW_GS_SWITCH_DISABLE_SENTINEL, &st) == 0 ||
		    stat(RW_CONTROL_DISABLE_SENTINEL, &st) == 0) {
			return 0;
		}
		if (elevate_root() != 0) return 1;
		load_cfg(&cfg);
		/* Snapshot daily config only on fresh lobby entry (never overwrite an active snapshot). */
		if (stat(RW_GS_LOBBY_SAVED_DAILY_PATH, &st) != 0) {
			(void)save_cfg_to_path(RW_GS_LOBBY_SAVED_DAILY_PATH, &cfg);
		}
		(void)write_int_sysctl_best_effort("hw.nx789j_game_mode_active", 1);

		/* Non-destructive lobby console profile: elevate to at least RISE/AUTO/Gaming RGB. */
		eff = cfg;
		rw_control_cfg_clamp(&eff);
		if (eff.perf_mode < RW_PERF_RISE) {
			rw_control_apply_scene_preset(&eff, RW_PERF_RISE);
		}
		if (eff.fan_policy < RW_FAN_POLICY_AUTO) {
			eff.fan_policy = RW_FAN_POLICY_AUTO;
		}
		if (eff.rgb_mode == 0) {
			eff.rgb_mode = 4;
			if (eff.rgb_bright < 180) eff.rgb_bright = 200;
			if (eff.rgb_zones == 0) eff.rgb_zones = RW_RGB_ZONE_ALL;
		}
		rw_control_cfg_clamp(&eff);
		if (apply_perf_hw((rw_perf_mode_t)eff.perf_mode, false) != 0) return 1;
		(void)apply_fan_hw((rw_fan_policy_t)eff.fan_policy, eff.fan_manual_duty);
		(void)apply_rgb_hw(&eff);
		notify_all(true, true, true);
		(void)notify_post(RW_NOTIFY_GAMESPACE);
		(void)notify_post(RW_NOTIFY_GS_LOBBY_ENTER);
		return 0;
	}
	if (strcmp(argv[1], "lobby-exit") == 0 && argc == 2) {
		struct stat st;
		rw_control_cfg_t daily;

		if (elevate_root() != 0) return 1;
		clear_gs_active();
		if (stat(RW_GS_LOBBY_SAVED_DAILY_PATH, &st) == 0) {
			load_cfg_from_path(RW_GS_LOBBY_SAVED_DAILY_PATH, &daily);
			(void)save_cfg(&daily);
			(void)unlink(RW_GS_LOBBY_SAVED_DAILY_PATH);
		} else {
			load_cfg(&daily);
		}
		(void)write_int_sysctl_best_effort("hw.nx789j_game_mode_active", 0);
		if (apply_daily_restore_hw(&daily) != 0) return 1;
		notify_all(true, true, true);
		(void)notify_post(RW_NOTIFY_GAMESPACE);
		(void)notify_post(RW_NOTIFY_GS_LOBBY_EXIT);
		return 0;
	}
	if (strcmp(argv[1], "gs-enter") == 0 && argc == 3) {
		struct stat st;
		rw_gs_cfg_t gs;
		int idx;
		if (!rw_gs_valid_bundle_id(argv[2])) {
			fprintf(stderr, "rw-gamectl: invalid bundle_id\n");
			return 2;
		}
		if (stat(RW_GAMESPACE_DISABLE_SENTINEL, &st) == 0 ||
		    stat(RW_CONTROL_DISABLE_SENTINEL, &st) == 0) {
			return 0;
		}
		if (elevate_root() != 0) return 1;
		load_gs_cfg(&gs);
		if (!gs.enabled) return 0;
		idx = rw_gs_cfg_find(&gs, argv[2]);
		if (idx < 0 || !gs.games[idx].enabled) return 0;
		load_cfg(&cfg); /* read-only: NEVER call save_cfg() here! */
		if (apply_game_entry_hw(&cfg, &gs.games[idx]) != 0) return 1;
		notify_all(true, true, true);
		(void)notify_post(RW_NOTIFY_GAMESPACE);
		return 0;
	}
	if (strcmp(argv[1], "gs-exit") == 0 && argc == 2) {
		if (elevate_root() != 0) return 1;
		clear_gs_active();
		{
			rw_gs_cfg_t gs_boot;
			load_gs_cfg(&gs_boot);
			(void)write_int_sysctl_best_effort("hw.nx789j_slider_mode", gs_boot.slider_mode);
		}
		load_cfg(&cfg); /* read-only: NEVER call save_cfg() here! */
		if (apply_daily_restore_hw(&cfg) != 0) return 1;
		notify_all(true, true, true);
		(void)notify_post(RW_NOTIFY_GAMESPACE);
		return 0;
	}
	if (strcmp(argv[1], "gs-opt") == 0 && argc == 4) {
		rw_gs_cfg_t gs;
		rw_gs_active_t act;
		int v = 0;
		bool restored = false;
		if (!rw_ctrl_parse_i32(argv[3], &v) || (v != 0 && v != 1)) {
			fprintf(stderr, "rw-gamectl: gs-opt value must be 0 or 1\n");
			return 2;
		}
		if (elevate_root() != 0) return 1;
		load_gs_cfg(&gs);
		if (strcmp(argv[2], "enabled") == 0) {
			gs.enabled = v;
		} else if (strcmp(argv[2], "auto_restore") == 0) {
			gs.auto_restore = v;
		} else {
			fprintf(stderr, "rw-gamectl: unknown gs-opt '%s'\n", argv[2]);
			return 2;
		}
		int rc = save_gs_cfg(&gs);
		if (rc != 0) {
			fprintf(stderr, "rw-gamectl: save_gs_cfg failed: %s\n", strerror(rc));
			return 1;
		}
		if (strcmp(argv[2], "enabled") == 0 && v == 0) {
			load_gs_active(&act);
			if (act.active) {
				clear_gs_active();
				load_cfg(&cfg);
				(void)apply_daily_restore_hw(&cfg);
				restored = true;
			}
		}
		if (restored) notify_all(true, true, true);
		(void)notify_post(RW_NOTIFY_GAMESPACE);
		return 0;
	}
	if (strcmp(argv[1], "gs-set") == 0 && (argc == 11 || argc == 16)) {
		rw_gs_cfg_t gs;
		rw_gs_active_t act;
		rw_gs_game_t g;
		bool hw_changed = false;

		memset(&g, 0, sizeof(g));
		g.trig_mode = -1;
		g.trig_lx = 260u;
		g.trig_ly = 520u;
		g.trig_rx = 260u;
		g.trig_ry = 2168u;
		if (!rw_gs_valid_bundle_id(argv[2])) {
			fprintf(stderr, "rw-gamectl: invalid bundle_id\n");
			return 2;
		}
		snprintf(g.bundle_id, sizeof(g.bundle_id), "%s", argv[2]);
		rw_gs_sanitize_name(argv[3], g.display_name, sizeof(g.display_name));
		if (!rw_ctrl_parse_i32(argv[4], &g.enabled) || (g.enabled != 0 && g.enabled != 1) ||
		    !rw_ctrl_parse_i32(argv[5], &g.perf_mode) || g.perf_mode < -1 || g.perf_mode > RW_PERF_DIABLO ||
		    !rw_ctrl_parse_i32(argv[6], &g.fan_policy) || g.fan_policy < -1 || g.fan_policy > RW_FAN_POLICY_MANUAL ||
		    !rw_ctrl_parse_i32(argv[7], &g.fan_duty) || g.fan_duty < RW_FAN_DUTY_MIN_RUN || g.fan_duty > RW_FAN_DUTY_MAX ||
		    !rw_ctrl_parse_i32(argv[8], &g.rgb_mode) || g.rgb_mode < -1 || g.rgb_mode > 5 ||
		    !rw_ctrl_parse_i32(argv[9], &g.fs_mode) || g.fs_mode < RW_GS_FS_OFF || g.fs_mode > RW_GS_FS_FULL_ALL ||
		    !rw_ctrl_parse_i32(argv[10], &g.fs_margin_pt) || g.fs_margin_pt < 0 || g.fs_margin_pt > RW_GS_FS_MARGIN_MAX) {
			fprintf(stderr, "rw-gamectl: invalid gs-set arguments\n");
			return 2;
		}
		if (argc == 16) {
			int tm = -1, lx = 0, ly = 0, rx = 0, ry = 0;
			if (!rw_ctrl_parse_i32(argv[11], &tm) || tm < -1 || tm > 1 ||
			    !rw_ctrl_parse_i32(argv[12], &lx) || lx < 0 || lx >= (int)RW_GS_TRIG_FB_W ||
			    !rw_ctrl_parse_i32(argv[13], &ly) || ly < 0 || ly >= (int)RW_GS_TRIG_FB_H ||
			    !rw_ctrl_parse_i32(argv[14], &rx) || rx < 0 || rx >= (int)RW_GS_TRIG_FB_W ||
			    !rw_ctrl_parse_i32(argv[15], &ry) || ry < 0 || ry >= (int)RW_GS_TRIG_FB_H) {
				fprintf(stderr, "rw-gamectl: invalid gs-set trigger arguments\n");
				return 2;
			}
			g.trig_mode = tm;
			g.trig_lx = (uint32_t)lx;
			g.trig_ly = (uint32_t)ly;
			g.trig_rx = (uint32_t)rx;
			g.trig_ry = (uint32_t)ry;
		}
		rw_gs_game_clamp(&g);
		if (elevate_root() != 0) return 1;
		load_gs_cfg(&gs);
		if (argc == 11) {
			int prev_idx = rw_gs_cfg_find(&gs, g.bundle_id);
			if (prev_idx >= 0) {
				g.trig_mode = gs.games[prev_idx].trig_mode;
				g.trig_lx = gs.games[prev_idx].trig_lx;
				g.trig_ly = gs.games[prev_idx].trig_ly;
				g.trig_rx = gs.games[prev_idx].trig_rx;
				g.trig_ry = gs.games[prev_idx].trig_ry;
			}
		}
		if (!rw_gs_cfg_upsert(&gs, &g)) {
			fprintf(stderr, "rw-gamectl: gamespace list full (%u)\n", (unsigned)RW_GS_MAX_GAMES);
			return 1;
		}
		int rc = save_gs_cfg(&gs);
		if (rc != 0) {
			fprintf(stderr, "rw-gamectl: save_gs_cfg failed: %s\n", strerror(rc));
			return 1;
		}
		load_gs_active(&act);
		if (act.active && strcmp(act.bundle_id, g.bundle_id) == 0) {
			load_cfg(&cfg);
			if (!g.enabled || !gs.enabled) {
				clear_gs_active();
				(void)apply_daily_restore_hw(&cfg);
			} else {
				(void)apply_game_entry_hw(&cfg, &g);
			}
			hw_changed = true;
		}
		if (hw_changed) notify_all(true, true, true);
		(void)notify_post(RW_NOTIFY_GAMESPACE);
		return 0;
	}
	if (strcmp(argv[1], "gs-del") == 0 && argc == 3) {
		rw_gs_cfg_t gs;
		rw_gs_active_t act;
		bool hw_changed = false;
		if (!rw_gs_valid_bundle_id(argv[2])) {
			fprintf(stderr, "rw-gamectl: invalid bundle_id\n");
			return 2;
		}
		if (elevate_root() != 0) return 1;
		load_gs_cfg(&gs);
		(void)rw_gs_cfg_remove(&gs, argv[2]);
		int rc = save_gs_cfg(&gs);
		if (rc != 0) {
			fprintf(stderr, "rw-gamectl: save_gs_cfg failed: %s\n", strerror(rc));
			return 1;
		}
		load_gs_active(&act);
		if (act.active && strcmp(act.bundle_id, argv[2]) == 0) {
			clear_gs_active();
			load_cfg(&cfg);
			(void)apply_daily_restore_hw(&cfg);
			hw_changed = true;
		}
		if (hw_changed) notify_all(true, true, true);
		(void)notify_post(RW_NOTIFY_GAMESPACE);
		return 0;
	}
	if (strcmp(argv[1], "acl") == 0 && argc == 3) {
		int v = 0;
		if (!rw_ctrl_parse_i32(argv[2], &v) || (v != 0 && v != 1)) {
			fprintf(stderr, "rw-gamectl: acl must be 0 or 1\n");
			return 2;
		}
		if (elevate_root() != 0) return 1;
		int rc = write_int_sysctl_best_effort("hw.nx789j_panel_acl", v);
		if (rc != 0) {
			fprintf(stderr, "rw-gamectl: acl=%d failed: %s\n", v, strerror(rc));
			return 1;
		}
		if (v == 0) {
			(void)write_file_atomic(RW_PANEL_ACL_DISABLE_SENTINEL, "1\n", 2u);
		} else {
			if (unlink(RW_PANEL_ACL_DISABLE_SENTINEL) != 0 && errno != ENOENT) {
				fprintf(stderr, "rw-gamectl: warn unlink %s: %s\n",
				    RW_PANEL_ACL_DISABLE_SENTINEL, strerror(errno));
			}
		}
		(void)notify_post(RW_NOTIFY_GAMECTL);
		return 0;
	}
	if (strcmp(argv[1], "triggers-status") == 0 && argc == 2) {
		char sbuf[256] = {0};
		char mbuf[64] = {0};
		int en = 0;
		size_t sz = sizeof(en);
		if (sysctlbyname("hw.nx789j_triggers_enable", &en, &sz, NULL, 0) != 0) {
			en = -1;
		}
		(void)read_str_sysctl("hw.nx789j_triggers_map", mbuf, sizeof(mbuf));
		if (!read_str_sysctl("hw.nx789j_triggers_stats", sbuf, sizeof(sbuf))) {
			printf("triggers_available=0\n");
			return 0;
		}
		printf("triggers_available=1 enable=%d map=%s %s\n", en, mbuf, sbuf);
		return 0;
	}
	if (strcmp(argv[1], "triggers-enable") == 0 && argc == 3) {
		int v = 0;
		if (!rw_ctrl_parse_i32(argv[2], &v) || (v != 0 && v != 1)) {
			fprintf(stderr, "rw-gamectl: triggers-enable must be 0 or 1\n");
			return 2;
		}
		if (elevate_root() != 0) return 1;
		int rc = write_int_sysctl_best_effort("hw.nx789j_triggers_enable", v);
		if (rc != 0) {
			fprintf(stderr, "rw-gamectl: triggers-enable failed: %s\n", strerror(rc));
			return 1;
		}
		return 0;
	}
	if (strcmp(argv[1], "triggers-map") == 0 && argc == 3) {
		if (strlen(argv[2]) >= 60u) {
			fprintf(stderr, "rw-gamectl: triggers-map too long\n");
			return 2;
		}
		if (elevate_root() != 0) return 1;
		if (sysctlbyname("hw.nx789j_triggers_map", NULL, NULL,
		    (void *)argv[2], strlen(argv[2]) + 1u) != 0) {
			if (errno == ENOENT || errno == ENXIO) return 0;
			fprintf(stderr, "rw-gamectl: triggers-map failed: %s\n", strerror(errno));
			return 1;
		}
		return 0;
	}
	if (strcmp(argv[1], "triggers-aot") == 0 && argc == 2) {
		if (elevate_root() != 0) return 1;
		int rc = write_int_sysctl_best_effort("hw.nx789j_triggers_aot", 1);
		if (rc != 0) {
			fprintf(stderr, "rw-gamectl: triggers-aot failed: %s\n", strerror(rc));
			return 1;
		}
		return 0;
	}
	if (strcmp(argv[1], "lowpower") == 0 && argc == 3) {
		int on = 0;
		rw_gs_active_t act;
		if (!rw_ctrl_parse_i32(argv[2], &on) || (on != 0 && on != 1)) {
			fprintf(stderr, "rw-gamectl: lowpower value must be 0 or 1\n");
			return 2;
		}
		if (elevate_root() != 0) return 1;
		if (on) {
			int rc = write_file_atomic(RW_LOWPOWER_ACTIVE_PATH, "1\n", 2u);
			if (rc != 0) {
				fprintf(stderr, "rw-gamectl: write lowpower.active failed: %s\n", strerror(rc));
				return 1;
			}
		} else {
			if (unlink(RW_LOWPOWER_ACTIVE_PATH) != 0 && errno != ENOENT) {
				fprintf(stderr, "rw-gamectl: unlink lowpower.active failed: %s\n", strerror(errno));
				return 1;
			}
		}
		load_gs_active(&act);
		if (!act.active) {
			load_cfg(&cfg); /* read-only: preserve user's daily redmagic_control.conf */
			if (apply_daily_restore_hw(&cfg) != 0) return 1;
			notify_all(true, false, false);
		}
		return 0;
	}

	usage();
	return 2;
}
