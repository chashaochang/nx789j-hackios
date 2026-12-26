/*
 * rw_usbctl.c -- Minimal strictly-scoped setuid-root fallback helper for
 * NX789J Apple USB Device Mode toggle.
 *
 * Used ONLY if direct sysctlbyname("hw.nx789j_usb_mode") from SpringBoard returns EPERM.
 * On Wave-7+ kernels where hw.nx789j_usb_mode has CTLFLAG_ANYBODY + SpringBoard guard,
 * this helper is never spawned by the Control Center module.
 *
 * Allowed commands ONLY (never persist-on):
 *   rw-usbctl status
 *   rw-usbctl apple
 *   rw-usbctl debug
 */
#include <errno.h>
#include <stdio.h>
#include <string.h>
#include <sys/sysctl.h>
#include <unistd.h>

#include "rw_usbmode_core.h"

static int
rw_usbctl_sysctl_set(const char *name, int val, void *ctx)
{
	(void)ctx;
	errno = 0;
	if (sysctlbyname(name, NULL, NULL, &val, sizeof(val)) == 0) {
		return 0;
	}
	return (errno != 0) ? errno : EIO;
}

int
main(int argc, char **argv)
{
	int mode = 0;

	if (argc == 2 && strcmp(argv[1], "status") == 0) {
		int cur = 0;
		size_t csz = sizeof(cur);
		int apple_ncm = -1;
		size_t nsz = sizeof(apple_ncm);
		char stats[256];
		size_t ssz = sizeof(stats) - 1u;
		char out[384];

		if (sysctlbyname(RW_USBMODE_SYSCTL_MODE, &cur, &csz, NULL, 0) != 0) {
			fprintf(stderr, "rw-usbctl: %s failed: %s\n",
			    RW_USBMODE_SYSCTL_MODE, strerror(errno));
			return 1;
		}
		if (sysctlbyname(RW_USBMODE_SYSCTL_APPLE_NCM, &apple_ncm, &nsz, NULL, 0) != 0) {
			apple_ncm = -1;
		}
		stats[0] = '\0';
		if (sysctlbyname(RW_USBMODE_SYSCTL_MUX_STATS, stats, &ssz, NULL, 0) != 0) {
			snprintf(stats, sizeof(stats), "unavailable");
		} else {
			stats[ssz < sizeof(stats) ? ssz : sizeof(stats) - 1u] = '\0';
		}
		rw_usbmode_format_ctl_status(cur, apple_ncm, stats, out, sizeof(out));
		fputs(out, stdout);
		return 0;
	}

	if (argc != 2 || !rw_usbmode_parse_cli_arg(argv[1], &mode)) {
		fprintf(stderr, "usage: rw-usbctl {status|apple|debug}\n");
		return 2;
	}

	if (geteuid() == 0 && getuid() != 0) {
		(void)setuid(0);
	}

	bool apple_mode = (mode == 1);
	bool ncm_disabled = (access(RW_USBMODE_NCM_DISABLE_PATH, F_OK) == 0);
	const char *failed_sysctl = NULL;
	int err = rw_usbmode_execute_apply_plan(
	    apple_mode, ncm_disabled, rw_usbctl_sysctl_set, NULL, &failed_sysctl);
	if (err != 0) {
		fprintf(stderr, "rw-usbctl: set %s (mode=%d) failed (errno=%d: %s)\n",
		    failed_sysctl != NULL ? failed_sysctl : "?", mode, err, strerror(err));
		return 1;
	}
	return 0;
}
