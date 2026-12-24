/*
 * rw_patch_mg_screenclass.c -- Idempotent in-place MobileGestalt cache patcher for NX789J.
 *
 * Updates BOTH:
 *   1. CacheExtra["oBbtJ8x+s1q0OkaiocPuog"] (MainScreenStaticInfo) main-screen-class (-1 <-> 36)
 *      while preserving native 1216x2688 @ 3.0x display geometry.
 *   2. CacheData cached i32 slots (-1 <-> 36) verified by neighborhood signatures around
 *      ~0x0470 / ~0x15e0 (leaving display-corner-radius 62.0f and bool bitmap untouched).
 *
 * Preserves file size, inode, owner, and ACLs via targeted in-place pwrite().
 */
#if !defined(__APPLE__) && !defined(_GNU_SOURCE)
#define _GNU_SOURCE
#endif

#include <errno.h>
#include <fcntl.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#if defined(__has_include)
#  if __has_include("rw_display_align_core.h")
#    include "rw_display_align_core.h"
#  else
#    include "../../nx789j-hakios-ios26/userland/display_align/rw_display_align_core.h"
#  endif
#else
#  include "rw_display_align_core.h"
#endif

#define MG_CACHE_DEFAULT_PATH \
    "/private/var/containers/Shared/SystemGroup/systemgroup.com.apple.mobilegestaltcache/Library/Caches/com.apple.MobileGestalt.plist"

#define MG_MIN_SIZE 4096u
#define MG_MAX_SIZE 262144u

static const uint8_t k_static_info_prefix[20] = {
    0xc0, 0x04, 0x00, 0x00, /* width  = 1216 */
    0x80, 0x0a, 0x00, 0x00, /* height = 2688 */
    0xef, 0x01, 0x00, 0x00, /* dpi    = 495 */
    0x00, 0x00, 0x40, 0x40, /* scale  = 3.0f */
    0x00, 0x00, 0x00, 0x00  /* pad    = 0 */
};

static bool
read_all(int fd, uint8_t *buf, size_t len)
{
    size_t got = 0u;
    while (got < len) {
        ssize_t n = pread(fd, buf + got, len - got, (off_t)got);
        if (n < 0) {
            if (errno == EINTR) {
                continue;
            }
            return false;
        }
        if (n == 0) {
            return false;
        }
        got += (size_t)n;
    }
    return true;
}

static bool
pwrite_all(int fd, const uint8_t *buf, size_t len, off_t off)
{
    size_t sent = 0u;
    while (sent < len) {
        ssize_t n = pwrite(fd, buf + sent, len - sent, off + (off_t)sent);
        if (n < 0) {
            if (errno == EINTR) {
                continue;
            }
            return false;
        }
        if (n == 0) {
            return false;
        }
        sent += (size_t)n;
    }
    return true;
}

static size_t
count_matches(const uint8_t *buf, size_t len, const uint8_t tail4[4], size_t *first_off)
{
    uint8_t needle[24];
    memcpy(needle, k_static_info_prefix, sizeof(k_static_info_prefix));
    memcpy(needle + 20, tail4, 4);

    size_t cnt = 0u;
    if (len < sizeof(needle)) {
        return 0u;
    }
    for (size_t i = 0u; i <= len - sizeof(needle); i++) {
        if (memcmp(buf + i, needle, sizeof(needle)) == 0) {
            if (cnt == 0u && first_off != NULL) {
                *first_off = i;
            }
            cnt++;
        }
    }
    return cnt;
}

int
main(int argc, char **argv)
{
    bool revert = false;
    const char *path = MG_CACHE_DEFAULT_PATH;

    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--revert") == 0) {
            revert = true;
        } else if (argv[i][0] != '-') {
            path = argv[i];
        } else {
            fprintf(stderr, "Usage: %s [--revert] [plist_path]\n", argv[0]);
            return 2;
        }
    }

    const int32_t old_cls = revert ? RW_DA_MG_TARGET_CLASS : RW_DA_MG_ORIG_CLASS;
    const int32_t new_cls = revert ? RW_DA_MG_ORIG_CLASS : RW_DA_MG_TARGET_CLASS;
    uint8_t old_le[4];
    uint8_t new_le[4];
    rw_da_write_u32_le(old_le, (uint32_t)old_cls);
    rw_da_write_u32_le(new_le, (uint32_t)new_cls);

    int fd = open(path, O_RDWR | O_NOFOLLOW);
    if (fd < 0) {
        fprintf(stderr, "ERROR: open(%s) failed: %s\n", path, strerror(errno));
        return 1;
    }

    struct stat st;
    if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode)) {
        fprintf(stderr, "ERROR: %s is not a regular file\n", path);
        close(fd);
        return 1;
    }
    if ((uint64_t)st.st_size < MG_MIN_SIZE || (uint64_t)st.st_size > MG_MAX_SIZE) {
        fprintf(stderr, "ERROR: unexpected file size %lld\n", (long long)st.st_size);
        close(fd);
        return 1;
    }

    size_t len = (size_t)st.st_size;
    uint8_t *buf = (uint8_t *)malloc(len);
    if (buf == NULL) {
        fprintf(stderr, "ERROR: out of memory\n");
        close(fd);
        return 1;
    }

    if (!read_all(fd, buf, len)) {
        fprintf(stderr, "ERROR: failed to read %s: %s\n", path, strerror(errno));
        free(buf);
        close(fd);
        return 1;
    }

    if (memcmp(buf, "bplist00", 8) != 0) {
        fprintf(stderr, "ERROR: %s is not a binary plist\n", path);
        free(buf);
        close(fd);
        return 1;
    }

    size_t ce_old_off = 0u, ce_new_off = 0u;
    size_t ce_old_cnt = count_matches(buf, len, old_le, &ce_old_off);
    size_t ce_new_cnt = count_matches(buf, len, new_le, &ce_new_off);
    if (!((ce_old_cnt == 1u && ce_new_cnt == 0u) || (ce_old_cnt == 0u && ce_new_cnt == 1u))) {
        fprintf(stderr, "ERROR: unexpected CacheExtra match counts old(%d)=%zu new(%d)=%zu\n",
                old_cls, ce_old_cnt, new_cls, ce_new_cnt);
        free(buf);
        close(fd);
        return 1;
    }

    size_t cd_off = 0u, cd_len = 0u;
    if (!rw_da_find_bplist_cachedata(buf, len, &cd_off, &cd_len) ||
        cd_len < 0x80u || cd_off > len || cd_len > (len - cd_off)) {
        fprintf(stderr, "ERROR: failed to locate valid CacheData inside %s\n", path);
        free(buf);
        close(fd);
        return 1;
    }

    uint8_t *cd_orig = (uint8_t *)malloc(cd_len);
    if (cd_orig == NULL) {
        fprintf(stderr, "ERROR: out of memory\n");
        free(buf);
        close(fd);
        return 1;
    }
    memcpy(cd_orig, buf + cd_off, cd_len);

    size_t cd_patched = 0u;
    if (!rw_da_patch_mg_cachedata_val(buf + cd_off, cd_len, old_cls, new_cls, &cd_patched)) {
        fprintf(stderr, "ERROR: CacheData neighborhood validation failed (off=%zu len=%zu)\n",
                cd_off, cd_len);
        free(cd_orig);
        free(buf);
        close(fd);
        return 1;
    }

    if (ce_old_cnt == 0u && cd_patched == 0u) {
        printf("ALREADY_PATCHED cache_extra_off=%zu cache_data_off=%zu cache_data_len=%zu class=%d\n",
               ce_new_off, cd_off, cd_len, new_cls);
        free(cd_orig);
        free(buf);
        close(fd);
        return 0;
    }

    if (ce_old_cnt == 1u) {
        if (!pwrite_all(fd, new_le, sizeof(new_le), (off_t)(ce_old_off + 20u))) {
            fprintf(stderr, "ERROR: pwrite CacheExtra failed: %s\n", strerror(errno));
            free(cd_orig);
            free(buf);
            close(fd);
            return 1;
        }
    }

    if (cd_patched > 0u) {
        for (size_t off = 0u; off + 4u <= cd_len; off += 4u) {
            if (memcmp(cd_orig + off, buf + cd_off + off, 4u) != 0) {
                if (!pwrite_all(fd, buf + cd_off + off, 4u, (off_t)(cd_off + off))) {
                    fprintf(stderr, "ERROR: pwrite CacheData failed at +%zu: %s\n",
                            off, strerror(errno));
                    free(cd_orig);
                    free(buf);
                    close(fd);
                    return 1;
                }
            }
        }
    }

    (void)fsync(fd);
    free(cd_orig);
    free(buf);
    close(fd);

    printf("PATCHED cache_extra=%s(off=%zu) cache_data=%zu(off=%zu,len=%zu) class=%d\n",
           ce_old_cnt == 1u ? "1" : "already",
           ce_old_cnt == 1u ? ce_old_off : ce_new_off,
           cd_patched, cd_off, cd_len, new_cls);
    return 0;
}
