#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <unistd.h>

static int
check_mux_o_evtonly(void)
{
#ifdef O_EVTONLY
    int fd = open("/dev/redwood-mux", O_EVTONLY);
    if (fd < 0 && errno == EPERM) {
        printf("mux_o_evtonly=PASS(EPERM)\n");
        return 0;
    }
    if (fd >= 0) {
        (void)close(fd);
        printf("mux_o_evtonly=FAIL(opened)\n");
        return 1;
    }
    printf("mux_o_evtonly=WARN(errno=%d)\n", errno);
    return 0;
#else
    printf("mux_o_evtonly=SKIP(no O_EVTONLY)\n");
    return 0;
#endif
}

int
main(void)
{
    int rc = 0;
    int usb_mode = -1;
    size_t sz = sizeof(usb_mode);
    if (sysctlbyname("hw.nx789j_usb_mode", &usb_mode, &sz, NULL, 0) == 0) {
        printf("usb_mode=%d\n", usb_mode);
    }
    char buf[512];
    sz = sizeof(buf) - 1u;
    memset(buf, 0, sizeof(buf));
    if (sysctlbyname("hw.nx789j_usb_mux_stats", buf, &sz, NULL, 0) == 0) {
        buf[sz] = '\0';
        printf("usb_mux_stats=%s\n", buf);
    }
    rc |= check_mux_o_evtonly();

    const char *plists[] = {
        "/System/Library/LaunchDaemons/com.apple.mobile.lockdown.plist",
        "/System/Library/LaunchDaemons/com.apple.mobilebackup2.plist",
        "/System/Library/LaunchDaemons/com.apple.atc.plist",
        "/System/Library/LaunchDaemons/com.apple.afcd.plist",
        "/System/Library/LaunchDaemons/com.apple.airplayd.plist",
        "/System/Library/Audio/Plug-Ins/HAL/AirPlayHalogen.driver/AirPlayHalogen",
        "/System/Library/Audio/Plug-Ins/HAL/CarPlayHalogen.driver/CarPlayHalogen",
    };
    for (size_t i = 0u; i < sizeof(plists) / sizeof(plists[0]); i++) {
        printf("exists[%s]=%d\n", plists[i], access(plists[i], F_OK) == 0 ? 1 : 0);
    }
    const char *dirs[] = {
        "/private/var/mobile/Media/ApplicationArchives",
        "/private/var/db/lockdown",
    };
    for (size_t i = 0u; i < sizeof(dirs) / sizeof(dirs[0]); i++) {
        struct stat st;
        int ok = (stat(dirs[i], &st) == 0 && S_ISDIR(st.st_mode)) ? 1 : 0;
        printf("dir[%s]=%d\n", dirs[i], ok);
    }
    printf("PREFLIGHT_COMPLETE rc=%d\n", rc);
    return rc;
}
