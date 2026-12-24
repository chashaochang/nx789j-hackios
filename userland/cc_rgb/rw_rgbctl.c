/*
 * rw_rgbctl.c -- CLI & minimal setuid helper for NX789J AW22127 chassis RGB LED.
 * Installed as /var/jb/usr/bin/rw-rgb (0755) and /var/jb/usr/libexec/rw-rgbctl (4755).
 * Links ONLY libSystem.B (zero PrivateFrameworks).
 *
 * Usage:
 *   rw-rgb {off|solid|breathe|rainbow|gaming|cyber}
 *   rw-rgb color <RRGGBB>
 *   rw-rgb bright <0..255>
 *   rw-rgb zones <0..7|all|triggers|fan|logo>
 *   rw-rgb imax <0..12>
 *   rw-rgb {stats|status}
 */
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/sysctl.h>
#include <unistd.h>

#include "rw_rgb_core.h"

static int
write_int_sysctl(const char *name, int val)
{
	if (sysctlbyname(name, NULL, NULL, &val, sizeof(val)) != 0) {
		return errno != 0 ? errno : EIO;
	}
	return 0;
}

static int
read_stats(char *buf, size_t cap)
{
	size_t len = cap - 1u;

	if (sysctlbyname("hw.nx789j_rgb_stats", buf, &len, NULL, 0) != 0) {
		return errno != 0 ? errno : EIO;
	}
	buf[len < cap ? len : cap - 1u] = '\0';
	return 0;
}

static bool
parse_zones(const char *s, int *out)
{
	char *end = NULL;
	long v;

	if (strcmp(s, "all") == 0) { *out = RW_RGB_ZONE_ALL; return true; }
	if (strcmp(s, "triggers") == 0) { *out = RW_RGB_ZONE_TRIGGERS; return true; }
	if (strcmp(s, "fan") == 0) { *out = RW_RGB_ZONE_FAN; return true; }
	if (strcmp(s, "logo") == 0) { *out = RW_RGB_ZONE_LOGO; return true; }
	v = strtol(s, &end, 0);
	if (end == s || *end != '\0' || v < 0 || v > RW_RGB_ZONE_ALL) {
		return false;
	}
	*out = (int)v;
	return true;
}

static bool
parse_hex24(const char *s, int *out)
{
	char *end = NULL;
	unsigned long v;

	if (s[0] == '#') {
		s++;
	} else if (s[0] == '0' && (s[1] == 'x' || s[1] == 'X')) {
		s += 2;
	}
	if (s[0] == '\0') {
		return false;
	}
	v = strtoul(s, &end, 16);
	if (end == s || *end != '\0' || v > 0xFFFFFFUL) {
		return false;
	}
	*out = (int)v;
	return true;
}

static bool
parse_range_int(const char *s, int lo, int hi, int *out)
{
	char *end = NULL;
	long v = strtol(s, &end, 0);

	if (end == s || *end != '\0' || v < lo || v > hi) {
		return false;
	}
	*out = (int)v;
	return true;
}

static void
usage(void)
{
	fprintf(stderr,
	    "usage: rw-rgb {off|solid|breathe|rainbow|gaming|cyber|stats|status}\n"
	    "       rw-rgb color <RRGGBB> | bright <0..255> | zones <0..7|all|triggers|fan|logo> | imax <0..12>\n");
}

int
main(int argc, char **argv)
{
	char buf[320];
	rw_rgb_mode_t mode;
	int val = 0;
	int err = 0;

	if (argc < 2) {
		usage();
		return 2;
	}

	if (argc == 2 && (strcmp(argv[1], "stats") == 0 || strcmp(argv[1], "status") == 0)) {
		err = read_stats(buf, sizeof(buf));
		if (err != 0) {
			fprintf(stderr, "rw-rgb: stats failed: %s\n", strerror(err));
			return 1;
		}
		puts(buf);
		return 0;
	}

	if (geteuid() == 0 && getuid() != 0) {
		(void)setuid(0);
	}

	if (argc == 2 && rw_rgb_parse_mode(argv[1], &mode)) {
		err = write_int_sysctl("hw.nx789j_rgb_mode", (int)mode);
		if (err != 0) {
			fprintf(stderr, "rw-rgb: set mode %s failed: %s\n", argv[1], strerror(err));
			return 1;
		}
		return 0;
	}

	if (argc == 3 && strcmp(argv[1], "color") == 0) {
		if (!parse_hex24(argv[2], &val)) {
			usage();
			return 2;
		}
		err = write_int_sysctl("hw.nx789j_rgb_color", val);
		if (err != 0) {
			fprintf(stderr, "rw-rgb: set color failed: %s\n", strerror(err));
			return 1;
		}
		return 0;
	}

	if (argc == 3 && strcmp(argv[1], "bright") == 0) {
		if (!parse_range_int(argv[2], 0, 255, &val)) {
			usage();
			return 2;
		}
		err = write_int_sysctl("hw.nx789j_rgb_brightness", val);
		if (err != 0) {
			fprintf(stderr, "rw-rgb: set bright failed: %s\n", strerror(err));
			return 1;
		}
		return 0;
	}

	if (argc == 3 && strcmp(argv[1], "zones") == 0) {
		if (!parse_zones(argv[2], &val)) {
			usage();
			return 2;
		}
		err = write_int_sysctl("hw.nx789j_rgb_zones", val);
		if (err != 0) {
			fprintf(stderr, "rw-rgb: set zones failed: %s\n", strerror(err));
			return 1;
		}
		return 0;
	}

	if (argc == 3 && strcmp(argv[1], "imax") == 0) {
		if (!parse_range_int(argv[2], 0, RW_RGB_IMAX_MAX, &val)) {
			usage();
			return 2;
		}
		err = write_int_sysctl("hw.nx789j_rgb_imax", val);
		if (err != 0) {
			fprintf(stderr, "rw-rgb: set imax failed: %s\n", strerror(err));
			return 1;
		}
		return 0;
	}

	usage();
	return 2;
}
