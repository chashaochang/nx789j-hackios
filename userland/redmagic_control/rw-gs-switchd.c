/*
 * rw-gs-switchd.c -- Lightweight LaunchDaemon monitoring NX789J physical red
 * side switch for RedMagic Game Space ("红魔竞技空间").
 *
 * - Polls hw.nx789j_gamespace_switch (falls back automatically to
 *   hw.nx789j_slider_event on w27_full kernels).
 * - Strict silent boot (seq == 0 and initial daemon latch never fire).
 * - Respects kill-switch /var/jb/.gs_switch_disabled.
 * - Reads slider_mode from hw.nx789j_slider_mode (best-effort) or
 *   /private/var/hakios/gamespace.conf (0=iOS Mute, 1=RedMagic Game Space).
 * - Links ONLY /usr/lib/libSystem.B.dylib (ZERO PrivateFrameworks).
 */
#include <errno.h>
#include <fcntl.h>
#include <notify.h>
#include <signal.h>
#include <spawn.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <sys/wait.h>
#include <unistd.h>

#include "rw_gamespace_core.h"

extern int memorystatus_control(uint32_t command, int32_t pid, uint32_t flags,
                                void *buffer, size_t buffersize);

#define RW_MS_CMD_SET_MEMLIMIT_PROPERTIES 7u
#define RW_MS_CMD_GET_MEMLIMIT_PROPERTIES 8u
#define RW_JETSAM_BUMP_INTERVAL_MS        5000u

typedef struct {
	int32_t memlimit_active;
	uint32_t memlimit_active_attr;
	int32_t memlimit_inactive;
	uint32_t memlimit_inactive_attr;
} rw_ms_memlimit_props_t;

static void
rw_bump_pid_jetsam(int32_t pid, int32_t target_active, int32_t target_inactive, const char *label)
{
	rw_ms_memlimit_props_t props;
	memset(&props, 0, sizeof(props));
	if (memorystatus_control(RW_MS_CMD_GET_MEMLIMIT_PROPERTIES, pid, 0u, &props, sizeof(props)) != 0) {
		return;
	}
	if (props.memlimit_active < 0 || (props.memlimit_active >= target_active && props.memlimit_inactive >= target_inactive)) {
		return;
	}
	rw_ms_memlimit_props_t next = props;
	if (next.memlimit_active < target_active) next.memlimit_active = target_active;
	if (next.memlimit_inactive < target_inactive) next.memlimit_inactive = target_inactive;
	if (memorystatus_control(RW_MS_CMD_SET_MEMLIMIT_PROPERTIES, pid, 0u, &next, sizeof(next)) == 0) {
		fprintf(stdout, "rw-gs-switchd: jetsam bump %s pid=%d %d/%d -> %d/%d MB\n",
		    label, (int)pid, props.memlimit_active, props.memlimit_inactive,
		    next.memlimit_active, next.memlimit_inactive);
	}
}

static void
rw_scan_and_bump_jetsam(void)
{
	int mib[3] = { CTL_KERN, KERN_PROC, KERN_PROC_ALL };
	size_t sz = 0;
	if (sysctl(mib, 3, NULL, &sz, NULL, 0) != 0 || sz == 0) {
		return;
	}
	sz += sz / 8 + 4096;
	uint8_t *buf = malloc(sz);
	if (buf == NULL) {
		return;
	}
	if (sysctl(mib, 3, buf, &sz, NULL, 0) != 0) {
		free(buf);
		return;
	}
	size_t count = sz / sizeof(struct kinfo_proc);
	const struct kinfo_proc *procs = (const struct kinfo_proc *)buf;
	for (size_t i = 0; i < count; i++) {
		pid_t pid = procs[i].kp_proc.p_pid;
		const char *comm = procs[i].kp_proc.p_comm;
		if (pid <= 1 || comm[0] == '\0') {
			continue;
		}
		if (strcmp(comm, "gamepolicyd") == 0) {
			rw_bump_pid_jetsam((int32_t)pid, 48, 32, comm);
			continue;
		}
		if (strcmp(comm, "wxkb_plugin") == 0 ||
		    strncmp(comm, "KeyboardExtensi", 15) == 0 ||
		    strncmp(comm, "SogouInputExten", 15) == 0 ||
		    strncmp(comm, "BaiduInputExten", 15) == 0) {
			rw_bump_pid_jetsam((int32_t)pid, 512, 384, comm);
		}
	}
	free(buf);
}

#define RW_SWITCHD_POLL_US       150000u  /* 150 ms polling when awake & enabled */
#define RW_SWITCHD_IDLE_POLL_US  1500000u /* 1.5 s polling when screen off, mute mode, or disabled */
#define RW_SWITCHD_MISSING_US    2000000u /* 2 s retry if sysctl missing */

static const char *const kGameCtlPaths[] = {
	"/var/jb/usr/libexec/rw-gamectl",
	"/var/jb/usr/bin/rw-gamectl",
};

static const char *const kUiOpenPaths[] = {
	"/var/jb/usr/bin/uiopen",
	"/usr/bin/uiopen",
};

static const char *const kOpenUrlPaths[] = {
	"/var/jb/usr/bin/openurl",
	"/usr/bin/openurl",
};

static volatile sig_atomic_t g_stop = 0;

static void
on_signal(int sig)
{
	(void)sig;
	g_stop = 1;
}

static int
read_u64_sysctl(const char *name, uint64_t *out)
{
	uint64_t val = 0;
	size_t len = sizeof(val);
	if (sysctlbyname(name, &val, &len, NULL, 0) != 0) {
		return errno != 0 ? errno : EIO;
	}
	if (len != sizeof(val)) {
		return EIO;
	}
	*out = val;
	return 0;
}

static bool
read_int_sysctl(const char *name, int *out)
{
	int val = 0;
	size_t len = sizeof(val);
	if (sysctlbyname(name, &val, &len, NULL, 0) != 0 || len != sizeof(val)) {
		return false;
	}
	*out = val;
	return true;
}

static int
load_slider_mode(void)
{
	int kv = 0;
	if (read_int_sysctl("hw.nx789j_slider_mode", &kv) && rw_gs_valid_slider_mode(kv)) {
		return kv;
	}

	char buf[8192];
	int fd = open(RW_GAMESPACE_CONF_PATH, O_RDONLY | O_CLOEXEC);
	if (fd < 0) {
		return RW_SLIDER_MODE_MUTE;
	}
	ssize_t n = read(fd, buf, sizeof(buf) - 1);
	close(fd);
	if (n <= 0) {
		return RW_SLIDER_MODE_MUTE;
	}
	buf[n] = '\0';

	rw_gs_cfg_t gs;
	if (!rw_gs_cfg_parse(buf, &gs)) {
		return RW_SLIDER_MODE_MUTE;
	}
	return rw_gs_valid_slider_mode(gs.slider_mode) ? gs.slider_mode : RW_SLIDER_MODE_MUTE;
}

static bool
is_switch_disabled(void)
{
	struct stat st;
	return (stat(RW_GS_SWITCH_DISABLE_SENTINEL, &st) == 0);
}

static int
spawn_wait(const char *exe, char *const argv[])
{
	pid_t pid = -1;
	char *const envp[] = {
		(char *)"PATH=/var/jb/usr/bin:/var/jb/bin:/usr/bin:/bin",
		NULL,
	};
	int rc = posix_spawn(&pid, exe, NULL, NULL, argv, envp);
	if (rc != 0) {
		return rc;
	}
	int status = 0;
	while (waitpid(pid, &status, 0) < 0) {
		if (errno != EINTR) {
			return errno;
		}
	}
	if (!WIFEXITED(status) || WEXITSTATUS(status) != 0) {
		return EIO;
	}
	return 0;
}

static const char *
find_exec(const char *const *paths, size_t count)
{
	for (size_t i = 0; i < count; i++) {
		if (access(paths[i], X_OK) == 0) {
			return paths[i];
		}
	}
	return NULL;
}

static void
run_gamectl(const char *subcmd)
{
	const char *exe = find_exec(kGameCtlPaths, sizeof(kGameCtlPaths) / sizeof(kGameCtlPaths[0]));
	if (exe == NULL) {
		fprintf(stderr, "rw-gs-switchd: rw-gamectl not found\n");
		return;
	}
	char *argv[] = { (char *)exe, (char *)subcmd, NULL };
	int rc = spawn_wait(exe, argv);
	if (rc != 0) {
		fprintf(stderr, "rw-gs-switchd: %s %s failed (rc=%d)\n", exe, subcmd, rc);
	}
}

static void
open_gamespace_url(void)
{
	const char *uiopen = find_exec(kUiOpenPaths, sizeof(kUiOpenPaths) / sizeof(kUiOpenPaths[0]));
	if (uiopen != NULL) {
		char *argv[] = { (char *)uiopen, (char *)"--url", (char *)RW_GS_SWITCH_URL, NULL };
		int rc = spawn_wait(uiopen, argv);
		if (rc == 0) {
			return;
		}
		fprintf(stderr, "rw-gs-switchd: uiopen failed (rc=%d), trying openurl\n", rc);
	}
	const char *openurl = find_exec(kOpenUrlPaths, sizeof(kOpenUrlPaths) / sizeof(kOpenUrlPaths[0]));
	if (openurl != NULL) {
		char *argv[] = { (char *)openurl, (char *)RW_GS_SWITCH_URL, NULL };
		int rc = spawn_wait(openurl, argv);
		if (rc == 0) {
			return;
		}
		fprintf(stderr, "rw-gs-switchd: openurl failed (rc=%d)\n", rc);
		return;
	}
	fprintf(stderr, "rw-gs-switchd: no uiopen/openurl available for %s\n", RW_GS_SWITCH_URL);
}

static const char *
probe_switch_sysctl(void)
{
	uint64_t val = 0;
	if (read_u64_sysctl("hw.nx789j_gamespace_switch", &val) == 0) {
		return "hw.nx789j_gamespace_switch";
	}
	if (read_u64_sysctl("hw.nx789j_slider_event", &val) == 0) {
		return "hw.nx789j_slider_event";
	}
	return NULL;
}

int
main(int argc, char **argv)
{
	(void)argc;
	(void)argv;

	struct sigaction sa;
	memset(&sa, 0, sizeof(sa));
	sa.sa_handler = on_signal;
	(void)sigaction(SIGTERM, &sa, NULL);
	(void)sigaction(SIGINT, &sa, NULL);

	setvbuf(stdout, NULL, _IOLBF, 0);
	setvbuf(stderr, NULL, _IOLBF, 0);

	int tok_cfg = -1, tok_enter = -1, tok_exit = -1;
	(void)notify_register_check(RW_NOTIFY_GAMESPACE, &tok_cfg);
	(void)notify_register_check(RW_NOTIFY_GS_LOBBY_ENTER, &tok_enter);
	(void)notify_register_check(RW_NOTIFY_GS_LOBBY_EXIT, &tok_exit);

	rw_gs_sw_state_t sw;
	rw_gs_switch_state_init(&sw);
	int slider_mode = load_slider_mode();
	const char *sysctl_name = NULL;
	bool logged_missing = false;

	fprintf(stdout, "rw-gs-switchd: starting (slider_mode=%d disabled=%d)\n",
	    slider_mode, is_switch_disabled() ? 1 : 0);
	rw_scan_and_bump_jetsam();
	uint32_t jetsam_elapsed_ms = 0u;

	while (!g_stop) {
		if (sysctl_name == NULL) {
			sysctl_name = probe_switch_sysctl();
			if (sysctl_name == NULL) {
				if (!logged_missing) {
					fprintf(stderr, "rw-gs-switchd: neither hw.nx789j_gamespace_switch nor hw.nx789j_slider_event present; waiting\n");
					logged_missing = true;
				}
				usleep(RW_SWITCHD_MISSING_US);
				continue;
			}
			logged_missing = false;
			fprintf(stdout, "rw-gs-switchd: bound to %s\n", sysctl_name);
		}

		int check = 0;
		if (tok_cfg >= 0 && notify_check(tok_cfg, &check) == NOTIFY_STATUS_OK && check != 0) {
			int next_mode = load_slider_mode();
			if (next_mode != slider_mode) {
				slider_mode = next_mode;
				fprintf(stdout, "rw-gs-switchd: slider_mode -> %d\n", slider_mode);
			}
		}
		if (tok_enter >= 0 && notify_check(tok_enter, &check) == NOTIFY_STATUS_OK && check != 0) {
			sw.in_lobby = true;
		}
		if (tok_exit >= 0 && notify_check(tok_exit, &check) == NOTIFY_STATUS_OK && check != 0) {
			sw.in_lobby = false;
		}

		uint64_t word = 0;
		int rc = read_u64_sysctl(sysctl_name, &word);
		if (rc != 0) {
			fprintf(stderr, "rw-gs-switchd: read %s failed: %s\n", sysctl_name, strerror(rc));
			sysctl_name = NULL;
			usleep(RW_SWITCHD_MISSING_US);
			continue;
		}

		bool disabled = is_switch_disabled();
		bool was_init = sw.initialized;
		rw_gs_sw_action_t act = rw_gs_switch_step(&sw, word, slider_mode, disabled);
		if (!was_init && sw.initialized) {
			uint64_t seq = 0;
			bool on = false;
			rw_gs_unpack_slider_event(word, &seq, &on, NULL, NULL, NULL, NULL);
			fprintf(stdout, "rw-gs-switchd: silent latch seq=%llu on=%d\n",
			    (unsigned long long)seq, on ? 1 : 0);
		}

		if (act == RW_GS_SW_ENTER) {
			fprintf(stdout, "rw-gs-switchd: switch ON -> lobby-enter + %s\n", RW_GS_SWITCH_URL);
			run_gamectl("lobby-enter");
			(void)notify_post(RW_NOTIFY_GS_LOBBY_ENTER);
			open_gamespace_url();
		} else if (act == RW_GS_SW_EXIT) {
			fprintf(stdout, "rw-gs-switchd: switch OFF -> lobby-exit\n");
			(void)notify_post(RW_NOTIFY_GS_LOBBY_EXIT);
			run_gamectl("lobby-exit");
		}

		int panel_on = 1;
		(void)read_int_sysctl("hw.nx789j_panel_power", &panel_on);
		bool idle_sleep = (panel_on == 0 || slider_mode == RW_SLIDER_MODE_MUTE || disabled);
		uint32_t sleep_us = idle_sleep ? RW_SWITCHD_IDLE_POLL_US : RW_SWITCHD_POLL_US;
		if (panel_on != 0) {
			jetsam_elapsed_ms += sleep_us / 1000u;
			if (jetsam_elapsed_ms >= RW_JETSAM_BUMP_INTERVAL_MS) {
				jetsam_elapsed_ms = 0u;
				rw_scan_and_bump_jetsam();
			}
		}
		usleep(sleep_us);
	}

	if (tok_cfg >= 0) (void)notify_cancel(tok_cfg);
	if (tok_enter >= 0) (void)notify_cancel(tok_enter);
	if (tok_exit >= 0) (void)notify_cancel(tok_exit);
	fprintf(stdout, "rw-gs-switchd: exiting cleanly\n");
	return 0;
}
