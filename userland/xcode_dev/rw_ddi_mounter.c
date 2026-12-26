/*
 * rw_ddi_mounter.c -- Userspace UDIF (.dmg) + APFS DeveloperDiskImage extractor & mounter.
 *
 * Bridges mobile_storage_proxy (via libredwood26_lockdown.dylib) without AppleImage4.kext,
 * DiskImages2.kext, or graftdmg:
 *   - rw-ddi-mounter extract-test <in.dmg_or_apfs> <out_dir>
 *   - rw-ddi-mounter mount <in.dmg_or_apfs>
 *   - rw-ddi-mounter unmount
 *
 * Reuses XNU's portable read-only APFS parser (apfs_lib.c + apfs_zbitmap.c + apfs_deflate.c).
 * Zero PrivateFrameworks static linkage.
 */
#if defined(__linux__) && !defined(_DEFAULT_SOURCE)
#define _DEFAULT_SOURCE
#endif

#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <spawn.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>

#ifdef __APPLE__
#include <CoreFoundation/CoreFoundation.h>
#endif

#include "apfs_lib.h"
#include "rw_udif_dmg_core.h"

#define RW_DDI_ACTIVE_DIR     "/private/var/hakios/system_developer"
#define RW_DDI_NEW_DIR        "/private/var/hakios/system_developer.new"
#define RW_DDI_OLD_DIR        "/private/var/hakios/system_developer.old"
#define RW_DDI_TMP_APFS       "/private/var/tmp/rw_ddi_extracted.apfs"
#define RW_DDI_DAEMONS_DIR    "/private/var/hakios/ddi_daemons"
#define RW_DDI_STOCK_DAEMONS  "/private/var/hakios/ddi_daemons_stock"
#define RW_DDI_MOUNT_POINT    "/System/Developer"
#define RW_DDI_MARKER_NAME    ".rw_ddi_mounted"
#define RW_DDI_BINDFS_BIN     "/var/jb/usr/bin/nm-bindfs"
#define RW_DDI_LAUNCHCTL_BIN  "/var/jb/usr/bin/launchctl"
#define RW_DDI_UMOUNT_BIN     "/sbin/umount"
#define RW_DDI_MAX_DEPTH      32u

struct rw_apfs_slice_ctx {
    int fd;
    uint64_t base_off;
    uint64_t slice_len;
};

static int rw_slice_read(void *ctx, uint64_t off, void *buf, size_t len) {
    struct rw_apfs_slice_ctx *s = (struct rw_apfs_slice_ctx *)ctx;
    if (off > s->slice_len || len > s->slice_len - off) {
        return EIO;
    }
    uint64_t abs_off = s->base_off + off;
    uint8_t *p = (uint8_t *)buf;
    while (len > 0) {
        ssize_t n = pread(s->fd, p, len, (off_t)abs_off);
        if (n < 0) {
            if (errno == EINTR) continue;
            return errno;
        }
        if (n == 0) {
            return EIO;
        }
        p += (size_t)n;
        abs_off += (uint64_t)n;
        len -= (size_t)n;
    }
    return 0;
}

static bool rw_name_is_safe(const char *name, size_t name_len) {
    if (name == NULL || name_len == 0 || name_len >= NAME_MAX) {
        return false;
    }
    if ((name_len == 1 && name[0] == '.') ||
        (name_len == 2 && name[0] == '.' && name[1] == '.')) {
        return false;
    }
    for (size_t i = 0; i < name_len; i++) {
        if (name[i] == '/' || name[i] == '\0') {
            return false;
        }
    }
    return true;
}

static int rw_rm_rf(const char *path) {
    struct stat st;
    if (lstat(path, &st) != 0) {
        return (errno == ENOENT) ? 0 : -errno;
    }
    if (!S_ISDIR(st.st_mode)) {
        return (unlink(path) == 0) ? 0 : -errno;
    }
    DIR *d = opendir(path);
    if (d == NULL) {
        return -errno;
    }
    struct dirent *de;
    char child[PATH_MAX];
    int rc = 0;
    while ((de = readdir(d)) != NULL) {
        if (strcmp(de->d_name, ".") == 0 || strcmp(de->d_name, "..") == 0) {
            continue;
        }
        int n = snprintf(child, sizeof(child), "%s/%s", path, de->d_name);
        if (n <= 0 || (size_t)n >= sizeof(child)) {
            rc = -ENAMETOOLONG;
            break;
        }
        rc = rw_rm_rf(child);
        if (rc != 0) {
            break;
        }
    }
    closedir(d);
    if (rc == 0 && rmdir(path) != 0) {
        rc = -errno;
    }
    return rc;
}

static int rw_mkdir_p(const char *path, mode_t mode) {
    char tmp[PATH_MAX];
    size_t len = strlen(path);
    if (len == 0 || len >= sizeof(tmp)) {
        return -EINVAL;
    }
    memcpy(tmp, path, len + 1u);
    for (size_t i = 1; i < len; i++) {
        if (tmp[i] == '/') {
            tmp[i] = '\0';
            if (mkdir(tmp, mode) != 0 && errno != EEXIST) {
                return -errno;
            }
            tmp[i] = '/';
        }
    }
    if (mkdir(tmp, mode) != 0 && errno != EEXIST) {
        return -errno;
    }
    return 0;
}

struct rw_extract_ctx {
    struct apfs_vol *vol;
    char dst_path[PATH_MAX];
    size_t dst_len;
    unsigned int depth;
    uint8_t *io_buf;
    size_t io_cap;
    int first_err;
};

static int rw_extract_dir(struct rw_extract_ctx *ec, uint64_t dir_id);

static int rw_extract_cb(void *ctx, const char *name, size_t name_len, uint64_t file_id, uint8_t d_type) {
    struct rw_extract_ctx *ec = (struct rw_extract_ctx *)ctx;
    if (!rw_name_is_safe(name, name_len)) {
        return EIO;
    }
    if (ec->dst_len + 1u + name_len + 1u > sizeof(ec->dst_path)) {
        return ENAMETOOLONG;
    }
    size_t saved = ec->dst_len;
    ec->dst_path[ec->dst_len++] = '/';
    memcpy(ec->dst_path + ec->dst_len, name, name_len);
    ec->dst_len += name_len;
    ec->dst_path[ec->dst_len] = '\0';

    struct apfs_inode ino;
    int err = apfs_inode_get(ec->vol, file_id, &ino);
    if (err != 0) {
        ec->first_err = err;
        goto out;
    }

    uint16_t mode = (uint16_t)(ino.mode & 07777u);
    uint16_t fmt = (uint16_t)(ino.mode & APFS_S_IFMT);

    if (fmt == APFS_S_IFDIR || d_type == APFS_DT_DIR) {
        if (ec->depth >= RW_DDI_MAX_DEPTH) {
            err = ELOOP;
            goto out;
        }
        if (mkdir(ec->dst_path, (mode_t)(mode | 0700u)) != 0 && errno != EEXIST) {
            err = errno;
            goto out;
        }
        ec->depth++;
        err = rw_extract_dir(ec, file_id);
        ec->depth--;
        (void)chmod(ec->dst_path, (mode_t)(mode ? mode : 0755u));
    } else if (fmt == APFS_S_IFLNK || d_type == APFS_DT_LNK) {
        char target[PATH_MAX];
        size_t tlen = 0;
        err = apfs_readlink(ec->vol, ino.obj_id, target, sizeof(target) - 1u, &tlen);
        if (err == 0) {
            target[tlen] = '\0';
            (void)unlink(ec->dst_path);
            if (symlink(target, ec->dst_path) != 0) {
                err = errno;
            }
        }
    } else if (fmt == APFS_S_IFREG || d_type == APFS_DT_REG) {
        uint64_t fsize = ino.size;
        uint64_t logical_sz = 0;
        if (apfs_inode_size(ec->vol, &ino, &logical_sz) == 0) {
            fsize = logical_sz;
        }
        int ofd = open(ec->dst_path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, (mode_t)(mode | 0600u));
        if (ofd < 0) {
            err = errno;
            goto out;
        }
        struct apfs_cfile cf;
        memset(&cf, 0, sizeof(cf));
        cf.held = APFS_NO_PIECE;
        uint64_t off = 0;
        while (off < fsize) {
            size_t want = (fsize - off > (uint64_t)ec->io_cap) ? ec->io_cap : (size_t)(fsize - off);
            size_t got = 0;
            err = apfs_read_file(ec->vol, &ino, &cf, off, ec->io_buf, want, &got);
            if (err != 0) {
                break;
            }
            if (got == 0) {
                break;
            }
            size_t woff = 0;
            while (woff < got) {
                ssize_t w = write(ofd, ec->io_buf + woff, got - woff);
                if (w < 0) {
                    if (errno == EINTR) continue;
                    err = errno;
                    break;
                }
                woff += (size_t)w;
            }
            if (err != 0) {
                break;
            }
            off += (uint64_t)got;
        }
        apfs_cfile_fini(&cf);
        (void)fchmod(ofd, (mode_t)mode);
        if (close(ofd) != 0 && err == 0) {
            err = errno;
        }
    }

out:
    ec->dst_len = saved;
    ec->dst_path[ec->dst_len] = '\0';
    if (err != 0 && ec->first_err == 0) {
        ec->first_err = err;
    }
    return err;
}

static int rw_extract_dir(struct rw_extract_ctx *ec, uint64_t dir_id) {
    return apfs_readdir(ec->vol, dir_id, rw_extract_cb, ec);
}

static int rw_extract_ddi_to_dir(const char *in_path, const char *out_dir, const char *tmp_apfs_path) {
    uint64_t slice_off = 0;
    uint64_t slice_len = 0;
    bool used_tmp = false;
    const char *apfs_file = in_path;

    int rc = rw_udif_extract_apfs_from_file(in_path, tmp_apfs_path, &slice_off, &slice_len);
    if (rc == 0) {
        used_tmp = true;
        apfs_file = tmp_apfs_path;
    } else if (rc != RW_UDIF_ALREADY_RAW) {
        fprintf(stderr, "rw-ddi-mounter: failed to parse image %s (rc=%d)\n", in_path, rc);
        return rc;
    }

    int fd = open(apfs_file, O_RDONLY | O_CLOEXEC);
    if (fd < 0) {
        int e = -errno;
        if (used_tmp) unlink(tmp_apfs_path);
        return e;
    }
    struct stat st;
    if (fstat(fd, &st) != 0) {
        int e = -errno;
        close(fd);
        if (used_tmp) unlink(tmp_apfs_path);
        return e;
    }
    if (slice_len == 0 || slice_off + slice_len > (uint64_t)st.st_size) {
        slice_len = (uint64_t)st.st_size - slice_off;
    }

    struct rw_apfs_slice_ctx sctx;
    sctx.fd = fd;
    sctx.base_off = slice_off;
    sctx.slice_len = slice_len;

    struct apfs_dev dev;
    memset(&dev, 0, sizeof(dev));
    dev.ctx = &sctx;
    dev.read = rw_slice_read;
    dev.size = slice_len;

    struct apfs_nx nx;
    struct apfs_vol vol;
    memset(&nx, 0, sizeof(nx));
    memset(&vol, 0, sizeof(vol));

    int aerr = apfs_nx_open(&nx, &dev);
    if (aerr != 0) {
        fprintf(stderr, "rw-ddi-mounter: apfs_nx_open failed: %s\n", strerror(aerr));
        close(fd);
        if (used_tmp) unlink(tmp_apfs_path);
        return -aerr;
    }

    bool found_vol = false;
    for (uint32_t i = 0; i < APFS_NX_MAX_FILE_SYSTEMS; i++) {
        struct apfs_inode root_ino;
        if (nx.fs_oid[i] == 0) continue;
        if (apfs_vol_open(&nx, i, &vol) != 0) continue;
        if (apfs_inode_get(&vol, APFS_ROOT_DIR_INO_NUM, &root_ino) == 0) {
            found_vol = true;
            break;
        }
    }
    if (!found_vol) {
        fprintf(stderr, "rw-ddi-mounter: no readable APFS volume found\n");
        apfs_nx_close(&nx);
        close(fd);
        if (used_tmp) unlink(tmp_apfs_path);
        return -ENOENT;
    }

    (void)rw_rm_rf(out_dir);
    rc = rw_mkdir_p(out_dir, 0755);
    if (rc != 0) {
        apfs_nx_close(&nx);
        close(fd);
        if (used_tmp) unlink(tmp_apfs_path);
        return rc;
    }

    struct rw_extract_ctx *ec = (struct rw_extract_ctx *)calloc(1, sizeof(*ec));
    if (ec == NULL) {
        apfs_nx_close(&nx);
        close(fd);
        if (used_tmp) unlink(tmp_apfs_path);
        return -ENOMEM;
    }
    ec->vol = &vol;
    ec->io_cap = 65536u;
    ec->io_buf = (uint8_t *)malloc(ec->io_cap);
    if (ec->io_buf == NULL) {
        free(ec);
        apfs_nx_close(&nx);
        close(fd);
        if (used_tmp) unlink(tmp_apfs_path);
        return -ENOMEM;
    }
    size_t olen = strlen(out_dir);
    if (olen >= sizeof(ec->dst_path) - 32u) {
        free(ec->io_buf);
        free(ec);
        apfs_nx_close(&nx);
        close(fd);
        if (used_tmp) unlink(tmp_apfs_path);
        return -ENAMETOOLONG;
    }
    memcpy(ec->dst_path, out_dir, olen + 1u);
    ec->dst_len = olen;

    aerr = rw_extract_dir(ec, APFS_ROOT_DIR_INO_NUM);
    if (aerr == 0 && ec->first_err != 0) {
        aerr = ec->first_err;
    }
    free(ec->io_buf);
    free(ec);
    apfs_nx_close(&nx);
    close(fd);
    if (used_tmp) {
        (void)unlink(tmp_apfs_path);
    }
    if (aerr != 0) {
        fprintf(stderr, "rw-ddi-mounter: extract error: %s\n", strerror(aerr));
        return -aerr;
    }

    char marker[PATH_MAX];
    int mn = snprintf(marker, sizeof(marker), "%s/%s", out_dir, RW_DDI_MARKER_NAME);
    if (mn > 0 && (size_t)mn < sizeof(marker)) {
        int mfd = open(marker, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0644);
        if (mfd >= 0) {
            (void)write(mfd, "1\n", 2);
            close(mfd);
        }
    }
    return 0;
}

#ifdef __APPLE__
static int rw_spawn_wait(const char *bin, char *const argv[]) {
    char *const clean_env[] = {
        "PATH=/var/jb/usr/bin:/var/jb/bin:/usr/bin:/bin:/usr/sbin:/sbin",
        NULL,
    };
    pid_t pid = -1;
    int rc = posix_spawn(&pid, bin, NULL, NULL, argv, clean_env);
    if (rc != 0 || pid <= 0) {
        return rc != 0 ? -rc : -1;
    }
    int status = 0;
    while (waitpid(pid, &status, 0) < 0) {
        if (errno != EINTR) {
            return -errno;
        }
    }
    if (WIFEXITED(status)) {
        return WEXITSTATUS(status);
    }
    return -1;
}

static void rw_sanitize_and_bootstrap_dir(const char *src_dir, bool rewrite_prog_prefix) {
    DIR *d = opendir(src_dir);
    if (d == NULL) {
        return;
    }
    (void)rw_mkdir_p(RW_DDI_DAEMONS_DIR, 0755);
    struct dirent *de;
    while ((de = readdir(d)) != NULL) {
        size_t nlen = strlen(de->d_name);
        if (nlen < 7 || strcmp(de->d_name + nlen - 6, ".plist") != 0) {
            continue;
        }
        char spath[PATH_MAX], dpath[PATH_MAX];
        if (snprintf(spath, sizeof(spath), "%s/%s", src_dir, de->d_name) >= (int)sizeof(spath) ||
            snprintf(dpath, sizeof(dpath), "%s/%s", RW_DDI_DAEMONS_DIR, de->d_name) >= (int)sizeof(dpath)) {
            continue;
        }
        int fd = open(spath, O_RDONLY | O_CLOEXEC);
        if (fd < 0) continue;
        struct stat st;
        if (fstat(fd, &st) != 0 || st.st_size <= 0 || st.st_size > 1024 * 1024) {
            close(fd);
            continue;
        }
        uint8_t *raw = (uint8_t *)malloc((size_t)st.st_size);
        if (raw == NULL) {
            close(fd);
            continue;
        }
        ssize_t r = read(fd, raw, (size_t)st.st_size);
        close(fd);
        if (r != st.st_size) {
            free(raw);
            continue;
        }
        CFDataRef data = CFDataCreate(kCFAllocatorDefault, raw, (CFIndex)r);
        free(raw);
        if (data == NULL) continue;
        CFPropertyListRef pl = CFPropertyListCreateWithData(kCFAllocatorDefault, data, kCFPropertyListMutableContainersAndLeaves, NULL, NULL);
        CFRelease(data);
        if (pl == NULL || CFGetTypeID(pl) != CFDictionaryGetTypeID()) {
            if (pl != NULL) CFRelease(pl);
            continue;
        }
        CFMutableDictionaryRef dict = (CFMutableDictionaryRef)pl;
        CFDictionaryRemoveValue(dict, CFSTR("LimitLoadToDeveloperMode"));
        CFDictionaryRemoveValue(dict, CFSTR("_LimitLoadToDeviceTree"));
        CFDictionaryRemoveValue(dict, CFSTR("_Conclave"));
        CFDictionaryRemoveValue(dict, CFSTR("_DirtyJetsamPriority"));

        if (rewrite_prog_prefix) {
            CFTypeRef prog = CFDictionaryGetValue(dict, CFSTR("Program"));
            if (prog != NULL && CFGetTypeID(prog) == CFStringGetTypeID()) {
                char pbuf[PATH_MAX];
                if (CFStringGetCString((CFStringRef)prog, pbuf, sizeof(pbuf), kCFStringEncodingUTF8) &&
                    pbuf[0] == '/' && strncmp(pbuf, "/System/Developer/", 18) != 0) {
                    char cand[PATH_MAX];
                    if (snprintf(cand, sizeof(cand), "/private/var/hakios/system_developer%s", pbuf) < (int)sizeof(cand) &&
                        access(cand, X_OK) == 0) {
                        char newp[PATH_MAX];
                        if (snprintf(newp, sizeof(newp), "/System/Developer%s", pbuf) < (int)sizeof(newp)) {
                            CFStringRef ns = CFStringCreateWithCString(kCFAllocatorDefault, newp, kCFStringEncodingUTF8);
                            if (ns != NULL) {
                                CFDictionarySetValue(dict, CFSTR("Program"), ns);
                                CFRelease(ns);
                            }
                        }
                    }
                }
            }
        }

        CFDataRef outData = CFPropertyListCreateData(kCFAllocatorDefault, dict, kCFPropertyListXMLFormat_v1_0, 0, NULL);
        CFRelease(dict);
        if (outData == NULL) continue;
        int ofd = open(dpath, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0644);
        if (ofd >= 0) {
            (void)write(ofd, CFDataGetBytePtr(outData), (size_t)CFDataGetLength(outData));
            (void)fchmod(ofd, 0644);
            close(ofd);
        }
        CFRelease(outData);

        if (access(RW_DDI_LAUNCHCTL_BIN, X_OK) == 0) {
            char *argv[] = { (char *)RW_DDI_LAUNCHCTL_BIN, "bootstrap", "system", dpath, NULL };
            (void)rw_spawn_wait(RW_DDI_LAUNCHCTL_BIN, argv);
        }
    }
    closedir(d);
}

static int cmd_mount(const char *in_path) {
    int rc = rw_extract_ddi_to_dir(in_path, RW_DDI_NEW_DIR, RW_DDI_TMP_APFS);
    if (rc != 0) {
        return 1;
    }
    (void)rw_rm_rf(RW_DDI_OLD_DIR);
    if (access(RW_DDI_ACTIVE_DIR, F_OK) == 0) {
        (void)rename(RW_DDI_ACTIVE_DIR, RW_DDI_OLD_DIR);
    }
    if (rename(RW_DDI_NEW_DIR, RW_DDI_ACTIVE_DIR) != 0) {
        fprintf(stderr, "rw-ddi-mounter: rename failed: %s\n", strerror(errno));
        return 1;
    }
    (void)rw_rm_rf(RW_DDI_OLD_DIR);

    if (access(RW_DDI_BINDFS_BIN, X_OK) == 0) {
        char *argv_bind[] = { (char *)RW_DDI_BINDFS_BIN, (char *)RW_DDI_ACTIVE_DIR, (char *)RW_DDI_MOUNT_POINT, NULL };
        (void)rw_spawn_wait(RW_DDI_BINDFS_BIN, argv_bind);
    }

    rw_sanitize_and_bootstrap_dir(RW_DDI_ACTIVE_DIR "/Library/LaunchDaemons", true);
    rw_sanitize_and_bootstrap_dir(RW_DDI_ACTIVE_DIR "/System/Library/LaunchDaemons", true);
    rw_sanitize_and_bootstrap_dir(RW_DDI_STOCK_DAEMONS, false);
    return 0;
}

static int cmd_unmount(void) {
    DIR *d = opendir(RW_DDI_DAEMONS_DIR);
    if (d != NULL) {
        struct dirent *de;
        while ((de = readdir(d)) != NULL) {
            size_t nlen = strlen(de->d_name);
            if (nlen < 7 || strcmp(de->d_name + nlen - 6, ".plist") != 0) {
                continue;
            }
            char svc[PATH_MAX];
            if (snprintf(svc, sizeof(svc), "system/%.*s", (int)(nlen - 6), de->d_name) < (int)sizeof(svc) &&
                access(RW_DDI_LAUNCHCTL_BIN, X_OK) == 0) {
                char *argv[] = { (char *)RW_DDI_LAUNCHCTL_BIN, "bootout", svc, NULL };
                (void)rw_spawn_wait(RW_DDI_LAUNCHCTL_BIN, argv);
            }
        }
        closedir(d);
    }
    if (access(RW_DDI_UMOUNT_BIN, X_OK) == 0) {
        char *argv[] = { (char *)RW_DDI_UMOUNT_BIN, (char *)RW_DDI_MOUNT_POINT, NULL };
        if (rw_spawn_wait(RW_DDI_UMOUNT_BIN, argv) != 0) {
            (void)unmount(RW_DDI_MOUNT_POINT, MNT_FORCE);
        }
    } else {
        (void)unmount(RW_DDI_MOUNT_POINT, MNT_FORCE);
    }
    (void)unlink(RW_DDI_ACTIVE_DIR "/" RW_DDI_MARKER_NAME);
    return 0;
}
#endif /* __APPLE__ */

int main(int argc, char **argv) {
    if (argc < 2) {
        fprintf(stderr, "usage: rw-ddi-mounter extract-test <in> <out_dir> | mount <in> | unmount\n");
        return 2;
    }
    if (strcmp(argv[1], "extract-test") == 0 && argc == 4) {
        char tmp_path[PATH_MAX];
        snprintf(tmp_path, sizeof(tmp_path), "%s.tmp.apfs", argv[3]);
        int rc = rw_extract_ddi_to_dir(argv[2], argv[3], tmp_path);
        return (rc == 0) ? 0 : 1;
    }
#ifdef __APPLE__
    if (strcmp(argv[1], "mount") == 0 && argc == 3) {
        return cmd_mount(argv[2]);
    }
    if (strcmp(argv[1], "unmount") == 0 && argc == 2) {
        return cmd_unmount();
    }
#endif
    fprintf(stderr, "rw-ddi-mounter: invalid command/args\n");
    return 2;
}
