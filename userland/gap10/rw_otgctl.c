#include <errno.h>
#include <fcntl.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <unistd.h>

#include "rw_otg_fs_core.h"

#define RW_DRD_DEV_PATH   "/dev/redwood-usb-drd"
#define RW_USB_BLK_PATH   "/dev/rusb0"
#define RW_FILES_USB_DIR  "/private/var/mobile/Containers/Shared/AppGroup/USB-OTG"
#define RW_FILES_USB_ALT  "/private/var/mobile/Media/Downloads/USB-OTG"

#define RWDRD_ROLE_DEVICE 0u
#define RWDRD_ROLE_HOST   1u

/* Mirror of bsd/dev/redwood_usb_drd.h ioctl structs */
struct rw_drd_status_u {
    uint32_t current_role;
    uint32_t policy_mode;
    uint32_t cc_orient;
    uint32_t gpio61_raw;
    uint32_t battmgr_scope;
    uint32_t device_suspended;
    uint32_t host_active;
    uint32_t eusb2_rptr_mode;
    uint32_t switches_to_host;
    uint32_t switches_to_dev;
    uint32_t rollbacks;
    uint32_t ucsi_notifies;
    uint32_t altmode_notifies;
    uint16_t altmode_svid;
    uint8_t  altmode_dp_pin;
    uint8_t  altmode_hpd;
    int32_t  last_err;
};

#define RWDRD_IOC_GET_STATUS _IOR('D', 1, struct rw_drd_status_u)
#define RWDRD_IOC_SET_ROLE   _IOW('D', 2, uint32_t)

typedef struct {
    int fd;
} rw_blk_ctx_t;

static int
blk_read_sectors(void *ctx, uint64_t lba, uint32_t count, uint8_t *buf)
{
    rw_blk_ctx_t *bc = (rw_blk_ctx_t *)ctx;
    off_t off = (off_t)(lba * RW_OTG_SECTOR_SIZE);
    size_t want = (size_t)count * RW_OTG_SECTOR_SIZE;
    ssize_t r = pread(bc->fd, buf, want, off);
    return (r == (ssize_t)want) ? 0 : -1;
}

static int
read_sysctl_int(const char *name, int def_val)
{
    int v = def_val;
    size_t sz = sizeof(v);
    if (sysctlbyname(name, &v, &sz, NULL, 0) != 0) {
        return def_val;
    }
    return v;
}

static int
write_sysctl_int(const char *name, int val)
{
    return sysctlbyname(name, NULL, NULL, &val, sizeof(val));
}

static int
print_drd_status(void)
{
    int usb_mode = read_sysctl_int("hw.nx789j_usb_mode", -1);
    int audio_route = read_sysctl_int("hw.nx789j_audio_route", -1);
    char xhci_buf[512];
    size_t xsz = sizeof(xhci_buf) - 1u;
    memset(xhci_buf, 0, sizeof(xhci_buf));
    int has_xhci = (sysctlbyname("hw.nx789j_xhci_stats", xhci_buf, &xsz, NULL, 0) == 0);

    printf("usb_mode=%d audio_route=%d rusb0_present=%d\n",
        usb_mode, audio_route, access(RW_USB_BLK_PATH, F_OK) == 0 ? 1 : 0);

    int fd = open(RW_DRD_DEV_PATH, O_RDONLY);
    if (fd >= 0) {
        struct rw_drd_status_u st;
        memset(&st, 0, sizeof(st));
        if (ioctl(fd, RWDRD_IOC_GET_STATUS, &st) == 0) {
            printf("drd role=%u policy=%u cc=%u battmgr_scope=%u host_active=%u dev_susp=%u switches=%u/%u rollbacks=%u last_err=%d\n",
                st.current_role, st.policy_mode, st.cc_orient, st.battmgr_scope,
                st.host_active, st.device_suspended, st.switches_to_host, st.switches_to_dev,
                st.rollbacks, st.last_err);
        } else {
            printf("drd ioctl err=%d\n", errno);
        }
        (void)close(fd);
    } else {
        printf("drd dev open err=%d\n", errno);
    }
    if (has_xhci) {
        xhci_buf[xsz] = '\0';
        printf("xhci: %s\n", xhci_buf);
    }
    return 0;
}

static int
switch_role(uint32_t target, bool confirm_unplug_pc)
{
    int usb_mode = read_sysctl_int("hw.nx789j_usb_mode", 0);
    int fd = open(RW_DRD_DEV_PATH, O_RDWR);
    if (fd < 0) {
        fprintf(stderr, "open %s failed: %s\n", RW_DRD_DEV_PATH, strerror(errno));
        return 1;
    }
    struct rw_drd_status_u st;
    memset(&st, 0, sizeof(st));
    (void)ioctl(fd, RWDRD_IOC_GET_STATUS, &st);

    if (target == RWDRD_ROLE_HOST) {
        bool pc_sink = (st.battmgr_scope == 1u) || (st.device_suspended == 0u && st.current_role == RWDRD_ROLE_DEVICE && st.cc_orient != 0u);
        if (!rw_otg_can_switch_to_host(pc_sink, usb_mode, confirm_unplug_pc)) {
            fprintf(stderr,
                "REFUSED: active USB sink/PC session detected (usb_mode=%d cc=%u scope=%u). "
                "Disconnect PC first or pass --confirm-unplug-pc to avoid dropping COM3!\n",
                usb_mode, st.cc_orient, st.battmgr_scope);
            (void)close(fd);
            return 3;
        }
    }
    int rc = ioctl(fd, RWDRD_IOC_SET_ROLE, &target);
    (void)close(fd);
    if (rc != 0) {
        fprintf(stderr, "SET_ROLE(%u) failed: %s\n", target, strerror(errno));
        return 1;
    }
    if (target == RWDRD_ROLE_DEVICE) {
        (void)write_sysctl_int("hw.nx789j_audio_route", 0);
    }
    printf("role switched to %s\n", target == RWDRD_ROLE_HOST ? "HOST" : "DEVICE");
    return 0;
}

static int
sync_uac2_audio(void)
{
    char xhci_buf[512];
    size_t xsz = sizeof(xhci_buf) - 1u;
    memset(xhci_buf, 0, sizeof(xhci_buf));
    if (sysctlbyname("hw.nx789j_xhci_stats", xhci_buf, &xsz, NULL, 0) != 0) {
        fprintf(stderr, "hw.nx789j_xhci_stats unavailable\n");
        return 1;
    }
    xhci_buf[xsz] = '\0';
    int route = (strstr(xhci_buf, "uac2=1") != NULL || strstr(xhci_buf, "uac2=2") != NULL) ? 4 : 0;
    int rc = write_sysctl_int("hw.nx789j_audio_route", route);
    printf("uac2-sync route=%d rc=%d\n", route, rc);
    return rc == 0 ? 0 : 1;
}

static int
list_or_sync_usb_fs(bool do_sync, const char *dev_path)
{
    int fd = open(dev_path, O_RDONLY);
    if (fd < 0) {
        fprintf(stderr, "open %s failed: %s\n", dev_path, strerror(errno));
        return 1;
    }
    rw_blk_ctx_t bctx = { .fd = fd };
    rw_otg_bdev_t bd = { .ctx = &bctx, .read_sectors = blk_read_sectors, .total_sectors = 0ULL };
    rw_otg_part_t parts[RW_OTG_MAX_PARTITIONS];
    uint32_t pcnt = 0u;
    if (rw_otg_scan_partitions(&bd, parts, RW_OTG_MAX_PARTITIONS, &pcnt) != 0 || pcnt == 0u) {
        fprintf(stderr, "no MBR/GPT partitions found on %s\n", dev_path);
        (void)close(fd);
        return 2;
    }
    rw_otg_vol_t vol;
    int mrc = -1;
    for (uint32_t i = 0u; i < pcnt; i++) {
        if (rw_otg_mount_vol(&bd, parts[i].start_lba, &vol) == 0) {
            mrc = 0;
            break;
        }
    }
    if (mrc != 0) {
        fprintf(stderr, "no supported FAT32/exFAT volume found on %s\n", dev_path);
        (void)close(fd);
        return 3;
    }
    rw_otg_dirent_t ents[64];
    uint32_t ecnt = 0u;
    if (rw_otg_list_dir(&bd, &vol, vol.root_cluster, ents, 64u, &ecnt) != 0) {
        fprintf(stderr, "failed reading root directory\n");
        (void)close(fd);
        return 4;
    }
    printf("mounted fs=%s part_lba=%llu entries=%u\n",
        vol.type == RW_OTG_FS_EXFAT ? "exFAT" : "FAT32",
        (unsigned long long)vol.part_lba, ecnt);
    if (do_sync) {
        (void)mkdir(RW_FILES_USB_ALT, 0755);
    }
    for (uint32_t i = 0u; i < ecnt; i++) {
        printf("  %s  %10llu  %s\n", ents[i].is_dir ? "DIR " : "FILE",
            (unsigned long long)ents[i].file_size, ents[i].name);
        if (do_sync && !ents[i].is_dir && ents[i].file_size <= RW_OTG_MAX_EXPORT_BYTES) {
            if (strstr(ents[i].name, "..") != NULL || strchr(ents[i].name, '/') != NULL) {
                continue;
            }
            uint8_t *buf = (uint8_t *)malloc((size_t)(ents[i].file_size ? ents[i].file_size : 1u));
            if (buf == NULL) continue;
            size_t got = 0u;
            if (rw_otg_read_file(&bd, &vol, &ents[i], buf, (size_t)ents[i].file_size, &got) == 0) {
                char out_p[512];
                snprintf(out_p, sizeof(out_p), "%s/%s", RW_FILES_USB_ALT, ents[i].name);
                int ofd = open(out_p, O_WRONLY | O_CREAT | O_TRUNC, 0644);
                if (ofd >= 0) {
                    (void)write(ofd, buf, got);
                    (void)close(ofd);
                    (void)chown(out_p, 501, 501);
                }
            }
            free(buf);
        }
    }
    (void)close(fd);
    return 0;
}

int
main(int argc, char **argv)
{
    const char *sub = (argc >= 2) ? argv[1] : "status";
    bool confirm = false;
    for (int i = 2; i < argc; i++) {
        if (strcmp(argv[i], "--confirm-unplug-pc") == 0) {
            confirm = true;
        }
    }
    if (strcmp(sub, "preflight") == 0 || strcmp(sub, "status") == 0) {
        return print_drd_status();
    }
    if (strcmp(sub, "host") == 0) {
        return switch_role(RWDRD_ROLE_HOST, confirm);
    }
    if (strcmp(sub, "device") == 0) {
        return switch_role(RWDRD_ROLE_DEVICE, true);
    }
    if (strcmp(sub, "uac2-sync") == 0) {
        return sync_uac2_audio();
    }
    if (strcmp(sub, "usb-ls") == 0) {
        const char *dev = (argc >= 3 && argv[2][0] != '-') ? argv[2] : RW_USB_BLK_PATH;
        return list_or_sync_usb_fs(false, dev);
    }
    if (strcmp(sub, "usb-sync-files") == 0) {
        const char *dev = (argc >= 3 && argv[2][0] != '-') ? argv[2] : RW_USB_BLK_PATH;
        return list_or_sync_usb_fs(true, dev);
    }
    fprintf(stderr, "usage: rw-otgctl <preflight|status|host [--confirm-unplug-pc]|device|uac2-sync|usb-ls [dev]|usb-sync-files [dev]>\n");
    return 2;
}
