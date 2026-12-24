/*
 * rw_perfctl.c -- Strictly-allowlisted setuid-root helper for NX789J iOS 26.6.2
 * CPU/GPU performance profile control (RedwoodPerfModule Control Center tile).
 *
 * Links ONLY /usr/lib/libSystem.B.dylib (ZERO PrivateFrameworks).
 * Allowed subcommands: balanced | perf | gaming | turbo | status
 */
#include <errno.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/sysctl.h>
#include <unistd.h>

static int
read_sysctl_int(const char *name, int *out)
{
    int val = 0;
    size_t len = sizeof(val);
    if (sysctlbyname(name, &val, &len, NULL, 0) != 0) {
        return errno ? errno : EIO;
    }
    if (out) *out = val;
    return 0;
}

static int
write_sysctl_int(const char *name, int val)
{
    if (sysctlbyname(name, NULL, NULL, &val, sizeof(val)) != 0) {
        return errno ? errno : EIO;
    }
    return 0;
}

static bool
parse_kv_int(const char *s, const char *key, int *out)
{
    size_t klen = strlen(key);
    const char *p = s;
    while ((p = strstr(p, key)) != NULL) {
        if ((p == s || p[-1] == ' ' || p[-1] == '\t') && p[klen] == '=') {
            char *endp = NULL;
            long v = strtol(p + klen + 1, &endp, 10);
            if (endp != p + klen + 1) {
                *out = (int)v;
                return true;
            }
        }
        p += klen;
    }
    return false;
}

static int
cmd_status(void)
{
    int prof = 0, pb = 1, gpu_min = 0, gpu_lock = 0;
    int gpu_cur = 0, gpu_max = 0, soc_dc = -9999, batt_dc = -9999;
    char gbuf[512] = {0};
    char fbuf[512] = {0};
    size_t glen = sizeof(gbuf) - 1;
    size_t flen = sizeof(fbuf) - 1;

    (void)read_sysctl_int("hw.nx789j_cpu_profile", &prof);
    (void)read_sysctl_int("hw.nx789j_prime_bias", &pb);
    (void)read_sysctl_int("hw.nx789j_gpu_min_mhz", &gpu_min);
    (void)read_sysctl_int("hw.nx789j_gpu_lock_mhz", &gpu_lock);

    if (sysctlbyname("hw.nx789j_gpu_stats", gbuf, &glen, NULL, 0) == 0) {
        gbuf[glen < sizeof(gbuf) ? glen : sizeof(gbuf) - 1] = '\0';
        (void)parse_kv_int(gbuf, "cur_mhz", &gpu_cur);
        (void)parse_kv_int(gbuf, "max_mhz", &gpu_max);
    }
    if (sysctlbyname("hw.nx789j_fan_stats", fbuf, &flen, NULL, 0) == 0) {
        fbuf[flen < sizeof(fbuf) ? flen : sizeof(fbuf) - 1] = '\0';
        (void)parse_kv_int(fbuf, "soc_dc", &soc_dc);
        (void)parse_kv_int(fbuf, "batt_dc", &batt_dc);
    }

    const char *mode = "balanced";
    if (prof == 1) {
        mode = "perf";
    } else if (prof >= 2) {
        mode = (gpu_min >= 700) ? "turbo" : "gaming";
    }

    printf("mode=%s profile=%d prime_bias=%d gpu_cur=%d gpu_min=%d gpu_max=%d gpu_lock=%d soc_dc=%d batt_dc=%d\n",
           mode, prof, pb, gpu_cur, gpu_min, gpu_max, gpu_lock, soc_dc, batt_dc);
    return 0;
}

static int
apply_mode(int profile, int prime_bias, int gpu_min_mhz, bool ensure_auto_fan)
{
    if (setuid(0) != 0) {
        fprintf(stderr, "rw-perfctl: setuid(0) failed: %s\n", strerror(errno));
        return 1;
    }

    int rc = write_sysctl_int("hw.nx789j_cpu_profile", profile);
    if (rc != 0) {
        fprintf(stderr, "rw-perfctl: hw.nx789j_cpu_profile=%d failed: %s\n", profile, strerror(rc));
        return 1;
    }
    (void)write_sysctl_int("hw.nx789j_prime_bias", prime_bias);
    (void)write_sysctl_int("hw.nx789j_gpu_lock_mhz", 0);
    (void)write_sysctl_int("hw.nx789j_gpu_min_mhz", gpu_min_mhz);

    if (ensure_auto_fan) {
        int fan_auto = 0, fan_duty = 0;
        if (read_sysctl_int("hw.nx789j_fan_auto", &fan_auto) == 0 &&
            read_sysctl_int("hw.nx789j_fan_duty", &fan_duty) == 0 &&
            fan_auto == 0 && fan_duty == 0) {
            (void)write_sysctl_int("hw.nx789j_fan_auto", 2);
        }
    }
    return 0;
}

int
main(int argc, char **argv)
{
    if (argc != 2) {
        fprintf(stderr, "usage: rw-perfctl <balanced|perf|gaming|turbo|status>\n");
        return 2;
    }
    const char *cmd = argv[1];
    if (strcmp(cmd, "status") == 0) {
        return cmd_status();
    } else if (strcmp(cmd, "balanced") == 0) {
        return apply_mode(0, 1, 0, false);
    } else if (strcmp(cmd, "perf") == 0) {
        return apply_mode(1, 1, 0, false);
    } else if (strcmp(cmd, "gaming") == 0) {
        return apply_mode(2, 2, 607, false);
    } else if (strcmp(cmd, "turbo") == 0) {
        return apply_mode(2, 2, 734, true);
    }
    fprintf(stderr, "rw-perfctl: unknown mode '%s'\n", cmd);
    return 2;
}
