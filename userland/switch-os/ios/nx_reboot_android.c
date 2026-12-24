/*
 * nx_reboot_android.c — Tiny setuid-root helper for SwitchToAndroid.app on iOS 26.6.2.
 * Calls setuid(0), sync(), and reboot(RB_AUTOBOOT) -> cleanly reboots into DualBoot v10 -> Android 17.
 */
#include <sys/reboot.h>
#include <unistd.h>
#include <stdio.h>
#include <errno.h>

extern int reboot3(uint64_t howto);

int main(void) {
    (void)setuid(0);
    (void)setgid(0);
    sync();
    /* Try standard BSD reboot(0); fall back to reboot3(0) if needed */
    if (reboot(0) != 0) {
        (void)reboot3(0);
    }
    return errno ? 1 : 0;
}
