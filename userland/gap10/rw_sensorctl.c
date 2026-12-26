#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/sysctl.h>
#include <unistd.h>

#define RW_ALS_VHID_DISABLE "/var/jb/.als_vhid_disabled"
#define RW_SENSOR_EN_ACCEL  (1u << 0)
#define RW_SENSOR_EN_ALS    (1u << 1)
#define RW_SENSOR_EN_AUTOBL (1u << 2)
#define RW_SENSOR_EN_PROX   (1u << 5)

struct rw_sensor_evt {
    uint64_t timestamp_abs;
    uint32_t type;
    uint32_t flags;
    int32_t  v0;
    int32_t  v1;
    int32_t  v2;
};

static int
read_sensor_enable(int *out)
{
    size_t sz = sizeof(*out);
    return sysctlbyname("hw.nx789j_sensor_enable", out, &sz, NULL, 0);
}

static int
write_sensor_enable(int val)
{
    return sysctlbyname("hw.nx789j_sensor_enable", NULL, NULL, &val, sizeof(val));
}

static void
print_status(void)
{
    char buf[1024];
    size_t sz = sizeof(buf) - 1u;
    int en = 0;
    if (read_sensor_enable(&en) == 0) {
        printf("hw.nx789j_sensor_enable=0x%x (accel=%d als=%d kern_autobl=%d prox=%d)\n",
            (unsigned)en,
            (en & (int)RW_SENSOR_EN_ACCEL) ? 1 : 0,
            (en & (int)RW_SENSOR_EN_ALS) ? 1 : 0,
            (en & (int)RW_SENSOR_EN_AUTOBL) ? 1 : 0,
            (en & (int)RW_SENSOR_EN_PROX) ? 1 : 0);
    } else {
        printf("hw.nx789j_sensor_enable=ERR(%d)\n", errno);
    }
    printf("als_vhid_disabled=%d\n", access(RW_ALS_VHID_DISABLE, F_OK) == 0 ? 1 : 0);
    memset(buf, 0, sizeof(buf));
    if (sysctlbyname("hw.nx789j_sensor_stats", buf, &sz, NULL, 0) == 0) {
        buf[sz] = '\0';
        printf("%s\n", buf);
    } else {
        printf("hw.nx789j_sensor_stats=ERR(%d)\n", errno);
    }
}

static int
sample_als(int sec)
{
    if (sec < 1) sec = 1;
    if (sec > 30) sec = 30;
    int fd = open("/dev/redwood-sensors", O_RDONLY | O_NONBLOCK);
    if (fd < 0) {
        fprintf(stderr, "open /dev/redwood-sensors failed: %s\n", strerror(errno));
        return 1;
    }
    int count = 0;
    for (int i = 0; i < sec * 10; i++) {
        struct rw_sensor_evt ev;
        ssize_t n = read(fd, &ev, sizeof(ev));
        while (n == (ssize_t)sizeof(ev)) {
            if (ev.type == 3u) {
                printf("ALS raw_milli_lux=%d flags=0x%x ts=%llu\n",
                    ev.v0, ev.flags, (unsigned long long)ev.timestamp_abs);
                count++;
            } else if (ev.type == 4u) {
                printf("PROX near=%u flags=0x%x ts=%llu\n",
                    ev.flags & 1u, ev.flags, (unsigned long long)ev.timestamp_abs);
            }
            n = read(fd, &ev, sizeof(ev));
        }
        usleep(100000u);
    }
    (void)close(fd);
    printf("als_samples=%d\n", count);
    return 0;
}

int
main(int argc, char **argv)
{
    if (argc < 2 || strcmp(argv[1], "status") == 0) {
        print_status();
        return 0;
    }
    if (strcmp(argv[1], "autobl-vhid") == 0 && argc >= 3) {
        if (strcmp(argv[2], "on") == 0) {
            (void)unlink(RW_ALS_VHID_DISABLE);
            int en = 0;
            if (read_sensor_enable(&en) == 0) {
                en |= (int)(RW_SENSOR_EN_ACCEL | RW_SENSOR_EN_ALS);
                (void)write_sensor_enable(en);
            }
            printf("autobl-vhid=on (respring backboardd to attach ALS vHID)\n");
            return 0;
        }
        if (strcmp(argv[2], "off") == 0) {
            int fd = open(RW_ALS_VHID_DISABLE, O_WRONLY | O_CREAT | O_TRUNC, 0644);
            if (fd >= 0) (void)close(fd);
            printf("autobl-vhid=off\n");
            return 0;
        }
    }
    if (strcmp(argv[1], "autobl-kern") == 0 && argc >= 3) {
        int en = 0;
        if (read_sensor_enable(&en) != 0) {
            return 1;
        }
        if (strcmp(argv[2], "on") == 0) {
            en |= (int)(RW_SENSOR_EN_ACCEL | RW_SENSOR_EN_ALS | RW_SENSOR_EN_AUTOBL);
        } else if (strcmp(argv[2], "off") == 0) {
            en &= ~(int)RW_SENSOR_EN_AUTOBL;
        } else {
            return 2;
        }
        int rc = write_sensor_enable(en);
        printf("autobl-kern rc=%d enable=0x%x\n", rc, (unsigned)en);
        return rc == 0 ? 0 : 1;
    }
    if (strcmp(argv[1], "prox-enable") == 0 && argc >= 3) {
        int en = 0;
        if (read_sensor_enable(&en) != 0) {
            return 1;
        }
        if (strcmp(argv[2], "on") == 0) {
            en |= (int)RW_SENSOR_EN_PROX;
        } else if (strcmp(argv[2], "off") == 0) {
            en &= ~(int)RW_SENSOR_EN_PROX;
        } else {
            return 2;
        }
        int rc = write_sensor_enable(en);
        printf("prox-enable rc=%d enable=0x%x\n", rc, (unsigned)en);
        return rc == 0 ? 0 : 1;
    }
    if (strcmp(argv[1], "prox-check") == 0) {
        print_status();
        return 0;
    }
    if (strcmp(argv[1], "als-sample") == 0) {
        int sec = (argc >= 3) ? atoi(argv[2]) : 5;
        return sample_als(sec);
    }
    fprintf(stderr, "usage: rw-sensorctl <status|autobl-vhid on|off|autobl-kern on|off|prox-enable on|off|prox-check|als-sample [sec]>\n");
    return 2;
}
