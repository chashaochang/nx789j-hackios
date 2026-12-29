/*
 * rw_ddi_activate.c -- Relocate extracted Personalized DDI onto /Developer when
 * /System/Developer does not exist on read-only APFS /.
 *
 * Actions (idempotent):
 *   1. In-place rewrite Mach-O LC_*_DYLIB / LC_RPATH strings from "/System/Developer"
 *      (17 B) -> "/Developer" (10 B), NUL-padded within the existing cmdsize.
 *   2. Preserve original Apple entitlements on every modified Mach-O via ldid -e / ldid -S.
 *   3. Bind-mount /private/var/hakios/system_developer onto /Developer (or /System/Developer
 *      if present) via /var/jb/usr/bin/nm-bindfs.
 *   4. Rewrite /private/var/hakios/ddi_daemons plist files (Program + ProgramArguments[0])
 *      and re-bootstrap them into launchd system domain.
 */
#include <CoreFoundation/CoreFoundation.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <mach-o/fat.h>
#include <mach-o/loader.h>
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

#define RW_DDI_SRC_DIR      "/private/var/hakios/system_developer"
#define RW_DDI_DAEMONS_DIR  "/private/var/hakios/ddi_daemons"
#define RW_DDI_SYSDEV_MP    "/System/Developer"
#define RW_DDI_DEV_MP       "/Developer"
#define RW_DDI_OLD_PREFIX   "/System/Developer"
#define RW_DDI_NEW_PREFIX   "/Developer"
#define RW_DDI_BINDFS_BIN   "/var/jb/usr/bin/nm-bindfs"
#define RW_DDI_UMOUNT_BIN   "/sbin/umount"
#define RW_DDI_LDID_BIN     "/var/jb/usr/bin/ldid"
#define RW_DDI_LAUNCHCTL    "/var/jb/usr/bin/launchctl"
#define RW_DDI_MAX_DEPTH    32u

#define RW_CS_ADHOC                 0x00000002u
#define RW_CSMAGIC_CODEDIRECTORY    0xfade0c02u
#define RW_CSMAGIC_EMBEDDED_SIG     0xfade0cc0u
#define RW_CSMAGIC_EMBEDDED_ENTS    0xfade7171u
#define RW_CSSLOT_CODEDIRECTORY     0u
#define RW_CSSLOT_ENTITLEMENTS      5u
#define RW_CS_MAX_BLOBS             64u
#define RW_CS_MAX_ENT_SIZE          (2u * 1024u * 1024u)

static const char *g_ldid_bin = RW_DDI_LDID_BIN;

static char *const kCleanEnv[] = {
    "PATH=/var/jb/usr/sbin:/var/jb/usr/bin:/var/jb/bin:/usr/sbin:/usr/bin:/sbin:/bin",
    NULL,
};

static int rw_spawn_wait(const char *bin, char *const argv[], int stdout_fd) {
    posix_spawn_file_actions_t fa;
    posix_spawn_file_actions_t *fap = NULL;
    if (stdout_fd >= 0) {
        if (posix_spawn_file_actions_init(&fa) == 0) {
            (void)posix_spawn_file_actions_adddup2(&fa, stdout_fd, STDOUT_FILENO);
            fap = &fa;
        }
    }
    pid_t pid = -1;
    int rc = posix_spawn(&pid, bin, fap, NULL, argv, kCleanEnv);
    if (fap != NULL) {
        posix_spawn_file_actions_destroy(fap);
    }
    if (rc != 0 || pid <= 0) {
        return rc != 0 ? rc : -1;
    }
    int status = 0;
    while (waitpid(pid, &status, 0) < 0) {
        if (errno != EINTR) {
            return errno;
        }
    }
    if (WIFEXITED(status)) {
        return WEXITSTATUS(status);
    }
    return -1;
}

static bool rw_rewrite_lc_string(uint8_t *lc_base, uint32_t cmdsize, uint32_t str_off) {
    if (str_off >= cmdsize) {
        return false;
    }
    char *s = (char *)(lc_base + str_off);
    size_t max_len = (size_t)(cmdsize - str_off);
    size_t cur_len = strnlen(s, max_len);
    if (cur_len >= max_len) {
        return false; /* not NUL-terminated inside cmdsize */
    }
    const size_t old_len = strlen(RW_DDI_OLD_PREFIX); /* 17 */
    const size_t new_len = strlen(RW_DDI_NEW_PREFIX); /* 10 */
    if (cur_len < old_len) {
        return false;
    }
    if (memcmp(s, RW_DDI_OLD_PREFIX, old_len) != 0) {
        return false;
    }
    if (s[old_len] != '/' && s[old_len] != '\0') {
        return false;
    }
    size_t tail_len = cur_len - old_len;
    memmove(s, RW_DDI_NEW_PREFIX, new_len);
    memmove(s + new_len, s + old_len, tail_len);
    memset(s + new_len + tail_len, 0, old_len - new_len);
    return true;
}

static bool rw_relocate_slice64(uint8_t *slice, size_t slice_sz) {
    if (slice_sz < sizeof(struct mach_header_64)) {
        return false;
    }
    const struct mach_header_64 *mh = (const struct mach_header_64 *)slice;
    if (mh->magic != MH_MAGIC_64) {
        return false;
    }
    if (mh->sizeofcmds > slice_sz - sizeof(struct mach_header_64)) {
        return false;
    }
    size_t off = sizeof(struct mach_header_64);
    size_t end = off + mh->sizeofcmds;
    bool changed = false;

    for (uint32_t i = 0; i < mh->ncmds; i++) {
        if (off + sizeof(struct load_command) > end) {
            break;
        }
        const struct load_command *lc = (const struct load_command *)(slice + off);
        if (lc->cmdsize < sizeof(struct load_command) || lc->cmdsize > end - off) {
            break;
        }
        switch (lc->cmd) {
        case LC_ID_DYLIB:
        case LC_LOAD_DYLIB:
        case LC_LOAD_WEAK_DYLIB:
        case LC_REEXPORT_DYLIB:
        case LC_LAZY_LOAD_DYLIB:
            if (lc->cmdsize >= sizeof(struct dylib_command)) {
                const struct dylib_command *dc = (const struct dylib_command *)lc;
                if (rw_rewrite_lc_string(slice + off, lc->cmdsize, dc->dylib.name.offset)) {
                    changed = true;
                }
            }
            break;
        case LC_RPATH:
            if (lc->cmdsize >= sizeof(struct rpath_command)) {
                const struct rpath_command *rc = (const struct rpath_command *)lc;
                if (rw_rewrite_lc_string(slice + off, lc->cmdsize, rc->path.offset)) {
                    changed = true;
                }
            }
            break;
        default:
            break;
        }
        off += lc->cmdsize;
    }
    return changed;
}

static uint32_t rw_be32(uint32_t v) {
#if __BYTE_ORDER__ == __ORDER_LITTLE_ENDIAN__
    return __builtin_bswap32(v);
#else
    return v;
#endif
}

static uint64_t rw_be64(uint64_t v) {
#if __BYTE_ORDER__ == __ORDER_LITTLE_ENDIAN__
    return __builtin_bswap64(v);
#else
    return v;
#endif
}

static uint32_t rw_read_be32(const uint8_t *p) {
    uint32_t v = 0;
    memcpy(&v, p, sizeof(v));
    return rw_be32(v);
}

struct rw_cs_info {
    bool all_slices_adhoc;
    size_t slice_count;
    char ident[256];
    uint8_t *ent_buf;
    size_t ent_len;
};

static void rw_cs_info_free(struct rw_cs_info *info) {
    if (info->ent_buf != NULL) {
        free(info->ent_buf);
        info->ent_buf = NULL;
    }
    info->ent_len = 0;
}

static bool rw_write_all_fd(int fd, const uint8_t *buf, size_t len) {
    size_t off = 0;
    while (off < len) {
        ssize_t w = write(fd, buf + off, len - off);
        if (w <= 0) {
            if (w < 0 && errno == EINTR) continue;
            return false;
        }
        off += (size_t)w;
    }
    return true;
}

static void rw_inspect_slice64_cs(const uint8_t *slice, size_t slice_sz, struct rw_cs_info *info) {
    if (slice_sz < sizeof(struct mach_header_64)) {
        info->all_slices_adhoc = false;
        return;
    }
    struct mach_header_64 mh;
    memcpy(&mh, slice, sizeof(mh));
    if (mh.magic != MH_MAGIC_64) {
        return;
    }
    info->slice_count++;
    if (mh.sizeofcmds > slice_sz - sizeof(struct mach_header_64)) {
        info->all_slices_adhoc = false;
        return;
    }

    size_t off = sizeof(struct mach_header_64);
    size_t end = off + mh.sizeofcmds;
    uint32_t sig_off = 0;
    uint32_t sig_sz = 0;
    bool found_sig = false;

    for (uint32_t i = 0; i < mh.ncmds; i++) {
        if (off + sizeof(struct load_command) > end) {
            break;
        }
        struct load_command lc;
        memcpy(&lc, slice + off, sizeof(lc));
        if (lc.cmdsize < sizeof(struct load_command) || lc.cmdsize > end - off) {
            break;
        }
        if (lc.cmd == LC_CODE_SIGNATURE && lc.cmdsize >= sizeof(struct linkedit_data_command)) {
            struct linkedit_data_command ldc;
            memcpy(&ldc, slice + off, sizeof(ldc));
            sig_off = ldc.dataoff;
            sig_sz = ldc.datasize;
            found_sig = true;
            break;
        }
        off += lc.cmdsize;
    }

    if (!found_sig || (size_t)sig_off > slice_sz || (size_t)sig_sz > slice_sz - (size_t)sig_off || sig_sz < 12u) {
        info->all_slices_adhoc = false;
        return;
    }

    const uint8_t *sb = slice + sig_off;
    uint32_t sb_magic = rw_read_be32(sb);
    uint32_t sb_len = rw_read_be32(sb + 4);
    uint32_t sb_count = rw_read_be32(sb + 8);
    if (sb_magic != RW_CSMAGIC_EMBEDDED_SIG || sb_len < 12u || sb_len > sig_sz ||
        sb_count > RW_CS_MAX_BLOBS || 12u + (size_t)sb_count * 8u > (size_t)sb_len) {
        info->all_slices_adhoc = false;
        return;
    }

    bool slice_adhoc = false;
    for (uint32_t i = 0; i < sb_count; i++) {
        const uint8_t *idx = sb + 12u + (size_t)i * 8u;
        uint32_t btype = rw_read_be32(idx);
        uint32_t boff = rw_read_be32(idx + 4);
        if (boff > sb_len || sb_len - boff < 8u) {
            continue;
        }
        const uint8_t *blob = sb + boff;
        uint32_t bmagic = rw_read_be32(blob);
        uint32_t blen = rw_read_be32(blob + 4);
        if (blen < 8u || blen > sb_len - boff) {
            continue;
        }

        if (btype == RW_CSSLOT_CODEDIRECTORY && bmagic == RW_CSMAGIC_CODEDIRECTORY && blen >= 44u) {
            uint32_t cd_flags = rw_read_be32(blob + 12);
            if ((cd_flags & RW_CS_ADHOC) != 0u) {
                slice_adhoc = true;
            }
            if (info->ident[0] == '\0') {
                uint32_t ident_off = rw_read_be32(blob + 20);
                if (ident_off < blen) {
                    const char *id_ptr = (const char *)(blob + ident_off);
                    size_t id_max = (size_t)(blen - ident_off);
                    size_t id_len = strnlen(id_ptr, id_max);
                    if (id_len > 0u && id_len < id_max && id_len < sizeof(info->ident)) {
                        bool ok = true;
                        for (size_t k = 0; k < id_len; k++) {
                            unsigned char ch = (unsigned char)id_ptr[k];
                            if (ch < 0x21u || ch > 0x7eu) {
                                ok = false;
                                break;
                            }
                        }
                        if (ok) {
                            memcpy(info->ident, id_ptr, id_len);
                            info->ident[id_len] = '\0';
                        }
                    }
                }
            }
        } else if (btype == RW_CSSLOT_ENTITLEMENTS && bmagic == RW_CSMAGIC_EMBEDDED_ENTS &&
                   info->ent_buf == NULL && blen > 8u && blen <= RW_CS_MAX_ENT_SIZE) {
            size_t xml_len = (size_t)(blen - 8u);
            uint8_t *xml = (uint8_t *)malloc(xml_len + 1u);
            if (xml != NULL) {
                memcpy(xml, blob + 8, xml_len);
                xml[xml_len] = '\0';
                if (strstr((const char *)xml, "<plist") != NULL) {
                    info->ent_buf = xml;
                    info->ent_len = xml_len;
                } else {
                    free(xml);
                }
            }
        }
    }

    if (!slice_adhoc) {
        info->all_slices_adhoc = false;
    }
}

static void rw_inspect_macho_cs(const uint8_t *buf, size_t fsz, struct rw_cs_info *info) {
    memset(info, 0, sizeof(*info));
    info->all_slices_adhoc = true;
    if (fsz < sizeof(uint32_t)) {
        info->all_slices_adhoc = false;
        return;
    }
    uint32_t magic = 0;
    memcpy(&magic, buf, sizeof(magic));
    if (magic == MH_MAGIC_64) {
        rw_inspect_slice64_cs(buf, fsz, info);
    } else if (magic == FAT_MAGIC || magic == FAT_CIGAM) {
        if (fsz < sizeof(struct fat_header)) {
            info->all_slices_adhoc = false;
            return;
        }
        bool swap = (magic == FAT_CIGAM);
        struct fat_header fh;
        memcpy(&fh, buf, sizeof(fh));
        uint32_t nfat = swap ? rw_be32(fh.nfat_arch) : fh.nfat_arch;
        if (nfat > 16u || sizeof(struct fat_header) + (size_t)nfat * sizeof(struct fat_arch) > fsz) {
            info->all_slices_adhoc = false;
            return;
        }
        for (uint32_t i = 0; i < nfat; i++) {
            struct fat_arch arch;
            memcpy(&arch, buf + sizeof(struct fat_header) + (size_t)i * sizeof(struct fat_arch), sizeof(arch));
            uint32_t aoff = swap ? rw_be32(arch.offset) : arch.offset;
            uint32_t asz = swap ? rw_be32(arch.size) : arch.size;
            if ((size_t)aoff <= fsz && (size_t)asz <= fsz - (size_t)aoff && asz >= sizeof(uint32_t)) {
                rw_inspect_slice64_cs(buf + aoff, (size_t)asz, info);
            } else {
                info->all_slices_adhoc = false;
            }
        }
    } else if (magic == FAT_MAGIC_64 || magic == FAT_CIGAM_64) {
        if (fsz < sizeof(struct fat_header)) {
            info->all_slices_adhoc = false;
            return;
        }
        bool swap = (magic == FAT_CIGAM_64);
        struct fat_header fh;
        memcpy(&fh, buf, sizeof(fh));
        uint32_t nfat = swap ? rw_be32(fh.nfat_arch) : fh.nfat_arch;
        if (nfat > 16u || sizeof(struct fat_header) + (size_t)nfat * sizeof(struct fat_arch_64) > fsz) {
            info->all_slices_adhoc = false;
            return;
        }
        for (uint32_t i = 0; i < nfat; i++) {
            struct fat_arch_64 arch;
            memcpy(&arch, buf + sizeof(struct fat_header) + (size_t)i * sizeof(struct fat_arch_64), sizeof(arch));
            uint64_t aoff = swap ? rw_be64(arch.offset) : arch.offset;
            uint64_t asz = swap ? rw_be64(arch.size) : arch.size;
            if (aoff <= (uint64_t)fsz && asz <= (uint64_t)fsz - aoff && asz >= sizeof(uint32_t)) {
                rw_inspect_slice64_cs(buf + (size_t)aoff, (size_t)asz, info);
            } else {
                info->all_slices_adhoc = false;
            }
        }
    } else {
        info->all_slices_adhoc = false;
    }

    if (info->slice_count == 0u) {
        info->all_slices_adhoc = false;
    }
}

static uint8_t *rw_read_file_all(const char *path, size_t *out_sz, struct stat *out_st) {
    int fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0) {
        return NULL;
    }
    struct stat st;
    if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode) || st.st_size < 32 || st.st_size > 128 * 1024 * 1024) {
        close(fd);
        return NULL;
    }
    size_t fsz = (size_t)st.st_size;
    uint8_t *buf = (uint8_t *)malloc(fsz);
    if (buf == NULL) {
        close(fd);
        return NULL;
    }
    size_t off = 0;
    while (off < fsz) {
        ssize_t r = pread(fd, buf + off, fsz - off, (off_t)off);
        if (r <= 0) {
            if (r < 0 && errno == EINTR) continue;
            free(buf);
            close(fd);
            return NULL;
        }
        off += (size_t)r;
    }
    close(fd);
    *out_sz = fsz;
    if (out_st != NULL) {
        *out_st = st;
    }
    return buf;
}

static int rw_resign_macho(const char *path, const char *ident, const uint8_t *ent_buf, size_t ent_len) {
    char ent_path[128];
    char iflag[272];
    char sflag[192];
    bool has_ent = (ent_buf != NULL && ent_len > 0u);
    ent_path[0] = '\0';

    if (has_ent) {
        snprintf(ent_path, sizeof(ent_path), "/private/var/tmp/rw_ddi_ent.%d.plist", (int)getpid());
        int efd = open(ent_path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0600);
        if (efd < 0) {
            fprintf(stderr, "rw-ddi-activate: open %s failed: %s\n", ent_path, strerror(errno));
            return -1;
        }
        bool wok = rw_write_all_fd(efd, ent_buf, ent_len);
        if (close(efd) != 0) wok = false;
        if (!wok) {
            (void)unlink(ent_path);
            fprintf(stderr, "rw-ddi-activate: write %s failed: %s\n", ent_path, strerror(errno));
            return -1;
        }
        snprintf(sflag, sizeof(sflag), "-S%s", ent_path);
    } else {
        snprintf(sflag, sizeof(sflag), "-S");
    }

    char *argv_s[8];
    int argc_s = 0;
    argv_s[argc_s++] = (char *)g_ldid_bin;
    argv_s[argc_s++] = (char *)"-Cadhoc";
    argv_s[argc_s++] = (char *)"-Hsha256";
    if (ident != NULL && ident[0] != '\0') {
        snprintf(iflag, sizeof(iflag), "-I%s", ident);
        argv_s[argc_s++] = iflag;
    }
    argv_s[argc_s++] = sflag;
    argv_s[argc_s++] = (char *)path;
    argv_s[argc_s] = NULL;

    int rc = rw_spawn_wait(g_ldid_bin, argv_s, -1);
    if (has_ent) {
        (void)unlink(ent_path);
    }
    if (rc != 0) {
        fprintf(stderr, "rw-ddi-activate: ldid -Cadhoc -Hsha256 failed on %s (rc=%d)\n", path, rc);
        return -1;
    }

    /* Post-sign self-check: ensure every 64-bit slice carries CS_ADHOC. */
    size_t verify_sz = 0;
    uint8_t *verify_buf = rw_read_file_all(path, &verify_sz, NULL);
    if (verify_buf == NULL) {
        fprintf(stderr, "rw-ddi-activate: post-sign read failed on %s\n", path);
        return -1;
    }
    struct rw_cs_info post;
    rw_inspect_macho_cs(verify_buf, verify_sz, &post);
    bool ok = (post.slice_count > 0u && post.all_slices_adhoc);
    rw_cs_info_free(&post);
    free(verify_buf);
    if (!ok) {
        fprintf(stderr, "rw-ddi-activate: post-sign CS_ADHOC check FAILED on %s\n", path);
        return -1;
    }
    return 0;
}

static int rw_relocate_macho_file(const char *path, int *relocated_count) {
    int fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0) {
        return 0;
    }
    uint32_t magic = 0;
    ssize_t mr = pread(fd, &magic, sizeof(magic), 0);
    close(fd);
    if (mr != (ssize_t)sizeof(magic)) {
        return 0;
    }
    if (magic != MH_MAGIC_64 && magic != FAT_MAGIC && magic != FAT_CIGAM &&
        magic != FAT_MAGIC_64 && magic != FAT_CIGAM_64) {
        return 0;
    }

    size_t fsz = 0;
    struct stat st;
    uint8_t *buf = rw_read_file_all(path, &fsz, &st);
    if (buf == NULL) {
        return 0;
    }

    struct rw_cs_info cs_info;
    rw_inspect_macho_cs(buf, fsz, &cs_info);

    bool changed = false;
    if (magic == MH_MAGIC_64) {
        changed = rw_relocate_slice64(buf, fsz);
    } else if (magic == FAT_MAGIC || magic == FAT_CIGAM) {
        bool swap = (magic == FAT_CIGAM);
        struct fat_header fh;
        memcpy(&fh, buf, sizeof(fh));
        uint32_t nfat = swap ? rw_be32(fh.nfat_arch) : fh.nfat_arch;
        if (nfat <= 16u && sizeof(struct fat_header) + (size_t)nfat * sizeof(struct fat_arch) <= fsz) {
            for (uint32_t i = 0; i < nfat; i++) {
                struct fat_arch arch;
                memcpy(&arch, buf + sizeof(struct fat_header) + (size_t)i * sizeof(struct fat_arch), sizeof(arch));
                uint32_t aoff = swap ? rw_be32(arch.offset) : arch.offset;
                uint32_t asz = swap ? rw_be32(arch.size) : arch.size;
                if ((size_t)aoff <= fsz && (size_t)asz <= fsz - (size_t)aoff) {
                    if (rw_relocate_slice64(buf + aoff, (size_t)asz)) {
                        changed = true;
                    }
                }
            }
        }
    } else {
        bool swap = (magic == FAT_CIGAM_64);
        struct fat_header fh;
        memcpy(&fh, buf, sizeof(fh));
        uint32_t nfat = swap ? rw_be32(fh.nfat_arch) : fh.nfat_arch;
        if (nfat <= 16u && sizeof(struct fat_header) + (size_t)nfat * sizeof(struct fat_arch_64) <= fsz) {
            for (uint32_t i = 0; i < nfat; i++) {
                struct fat_arch_64 arch;
                memcpy(&arch, buf + sizeof(struct fat_header) + (size_t)i * sizeof(struct fat_arch_64), sizeof(arch));
                uint64_t aoff = swap ? rw_be64(arch.offset) : arch.offset;
                uint64_t asz = swap ? rw_be64(arch.size) : arch.size;
                if (aoff <= (uint64_t)fsz && asz <= (uint64_t)fsz - aoff) {
                    if (rw_relocate_slice64(buf + (size_t)aoff, (size_t)asz)) {
                        changed = true;
                    }
                }
            }
        }
    }

    if (!changed && cs_info.all_slices_adhoc) {
        rw_cs_info_free(&cs_info);
        free(buf);
        return 0;
    }

    if (changed) {
        char tmp_path[PATH_MAX];
        int tn = snprintf(tmp_path, sizeof(tmp_path), "%s.rwtmp.%d", path, (int)getpid());
        if (tn <= 0 || (size_t)tn >= sizeof(tmp_path)) {
            rw_cs_info_free(&cs_info);
            free(buf);
            return -1;
        }
        int wfd = open(tmp_path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, st.st_mode & 07777);
        if (wfd < 0) {
            fprintf(stderr, "rw-ddi-activate: open temp %s failed: %s\n", tmp_path, strerror(errno));
            rw_cs_info_free(&cs_info);
            free(buf);
            return -1;
        }
        bool wok = rw_write_all_fd(wfd, buf, fsz);
        if (fchmod(wfd, st.st_mode & 07777) != 0) wok = false;
        if (fsync(wfd) != 0) wok = false;
        if (close(wfd) != 0) wok = false;
        if (!wok || rename(tmp_path, path) != 0) {
            fprintf(stderr, "rw-ddi-activate: atomic write %s failed: %s\n", path, strerror(errno));
            (void)unlink(tmp_path);
            rw_cs_info_free(&cs_info);
            free(buf);
            return -1;
        }
    }
    free(buf);

    int src = rw_resign_macho(path, cs_info.ident, cs_info.ent_buf, cs_info.ent_len);
    rw_cs_info_free(&cs_info);
    if (src != 0) {
        return -1;
    }
    (*relocated_count)++;
    return 0;
}

static int rw_walk_relocate(const char *dir_path, unsigned depth, int *relocated_count) {
    if (depth > RW_DDI_MAX_DEPTH) {
        return 0;
    }
    DIR *d = opendir(dir_path);
    if (d == NULL) {
        return 0;
    }
    struct dirent *de;
    char child[PATH_MAX];
    int rc = 0;
    while ((de = readdir(d)) != NULL) {
        if (strcmp(de->d_name, ".") == 0 || strcmp(de->d_name, "..") == 0) {
            continue;
        }
        int n = snprintf(child, sizeof(child), "%s/%s", dir_path, de->d_name);
        if (n <= 0 || (size_t)n >= sizeof(child)) {
            continue;
        }
        struct stat st;
        if (lstat(child, &st) != 0) {
            continue;
        }
        if (S_ISLNK(st.st_mode)) {
            continue;
        }
        if (S_ISDIR(st.st_mode)) {
            rc = rw_walk_relocate(child, depth + 1u, relocated_count);
            if (rc != 0) break;
        } else if (S_ISREG(st.st_mode)) {
            rc = rw_relocate_macho_file(child, relocated_count);
            if (rc != 0) break;
        }
    }
    closedir(d);
    return rc;
}

static CFStringRef rw_rewrite_cfstr_prefix(CFStringRef src) {
    char buf[PATH_MAX];
    if (src == NULL || !CFStringGetCString(src, buf, (CFIndex)sizeof(buf), kCFStringEncodingUTF8)) {
        return NULL;
    }
    const size_t old_len = strlen(RW_DDI_OLD_PREFIX);
    if (strncmp(buf, RW_DDI_OLD_PREFIX "/", old_len + 1u) != 0) {
        return NULL;
    }
    char out[PATH_MAX];
    int n = snprintf(out, sizeof(out), "%s%s", RW_DDI_NEW_PREFIX, buf + old_len);
    if (n <= 0 || (size_t)n >= sizeof(out)) {
        return NULL;
    }
    return CFStringCreateWithCString(kCFAllocatorDefault, out, kCFStringEncodingUTF8);
}

static int rw_rewrite_and_bootstrap_daemons(bool use_dev_mp, int *daemon_count) {
    DIR *d = opendir(RW_DDI_DAEMONS_DIR);
    if (d == NULL) {
        return 0;
    }
    struct dirent *de;
    while ((de = readdir(d)) != NULL) {
        size_t nlen = strlen(de->d_name);
        if (nlen < 7 || strcmp(de->d_name + nlen - 6, ".plist") != 0) {
            continue;
        }
        char ppath[PATH_MAX];
        if (snprintf(ppath, sizeof(ppath), "%s/%s", RW_DDI_DAEMONS_DIR, de->d_name) >= (int)sizeof(ppath)) {
            continue;
        }
        int fd = open(ppath, O_RDONLY | O_CLOEXEC);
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
        CFPropertyListRef pl = CFPropertyListCreateWithData(
            kCFAllocatorDefault, data, kCFPropertyListMutableContainersAndLeaves, NULL, NULL);
        CFRelease(data);
        if (pl == NULL || CFGetTypeID(pl) != CFDictionaryGetTypeID()) {
            if (pl != NULL) CFRelease(pl);
            continue;
        }
        CFMutableDictionaryRef dict = (CFMutableDictionaryRef)pl;

        char label[256];
        label[0] = '\0';
        CFTypeRef lbl_obj = CFDictionaryGetValue(dict, CFSTR("Label"));
        if (lbl_obj != NULL && CFGetTypeID(lbl_obj) == CFStringGetTypeID()) {
            (void)CFStringGetCString((CFStringRef)lbl_obj, label, (CFIndex)sizeof(label), kCFStringEncodingUTF8);
        }
        if (label[0] == '\0') {
            snprintf(label, sizeof(label), "%.*s", (int)(nlen - 6), de->d_name);
        }

        bool modified = false;
        if (use_dev_mp) {
            CFTypeRef prog = CFDictionaryGetValue(dict, CFSTR("Program"));
            if (prog != NULL && CFGetTypeID(prog) == CFStringGetTypeID()) {
                CFStringRef np = rw_rewrite_cfstr_prefix((CFStringRef)prog);
                if (np != NULL) {
                    CFDictionarySetValue(dict, CFSTR("Program"), np);
                    CFRelease(np);
                    modified = true;
                }
            }
            CFTypeRef args = CFDictionaryGetValue(dict, CFSTR("ProgramArguments"));
            if (args != NULL && CFGetTypeID(args) == CFArrayGetTypeID()) {
                CFMutableArrayRef ma = (CFMutableArrayRef)args;
                if (CFArrayGetCount(ma) >= 1) {
                    CFTypeRef a0 = CFArrayGetValueAtIndex(ma, 0);
                    if (a0 != NULL && CFGetTypeID(a0) == CFStringGetTypeID()) {
                        CFStringRef na0 = rw_rewrite_cfstr_prefix((CFStringRef)a0);
                        if (na0 != NULL) {
                            CFArraySetValueAtIndex(ma, 0, na0);
                            CFRelease(na0);
                            modified = true;
                        }
                    }
                }
            }
        }

        if (modified) {
            CFDataRef outData = CFPropertyListCreateData(
                kCFAllocatorDefault, dict, kCFPropertyListXMLFormat_v1_0, 0, NULL);
            if (outData != NULL) {
                char tmp[PATH_MAX];
                snprintf(tmp, sizeof(tmp), "%s.tmp.%d", ppath, (int)getpid());
                int ofd = open(tmp, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0644);
                if (ofd >= 0) {
                    const uint8_t *bp = CFDataGetBytePtr(outData);
                    size_t blen = (size_t)CFDataGetLength(outData);
                    size_t woff = 0;
                    bool wok = true;
                    while (woff < blen) {
                        ssize_t w = write(ofd, bp + woff, blen - woff);
                        if (w <= 0) {
                            if (w < 0 && errno == EINTR) continue;
                            wok = false;
                            break;
                        }
                        woff += (size_t)w;
                    }
                    (void)fchmod(ofd, 0644);
                    close(ofd);
                    if (wok) {
                        (void)rename(tmp, ppath);
                    } else {
                        (void)unlink(tmp);
                    }
                }
                CFRelease(outData);
            }
        }
        CFRelease(dict);

        char svc_sys[320], svc_usr[320];
        snprintf(svc_sys, sizeof(svc_sys), "system/%s", label);
        snprintf(svc_usr, sizeof(svc_usr), "user/501/%s", label);
        char *argv_bs[] = { (char *)RW_DDI_LAUNCHCTL, "bootout", svc_sys, NULL };
        char *argv_bu[] = { (char *)RW_DDI_LAUNCHCTL, "bootout", svc_usr, NULL };
        char *argv_boot[] = { (char *)RW_DDI_LAUNCHCTL, "bootstrap", "system", ppath, NULL };
        (void)rw_spawn_wait(RW_DDI_LAUNCHCTL, argv_bs, -1);
        (void)rw_spawn_wait(RW_DDI_LAUNCHCTL, argv_bu, -1);
        (void)rw_spawn_wait(RW_DDI_LAUNCHCTL, argv_boot, -1);
        (*daemon_count)++;
    }
    closedir(d);
    return 0;
}

static int rw_unmount_daemons_and_mp(void) {
    int removed = 0;
    DIR *d = opendir(RW_DDI_DAEMONS_DIR);
    if (d != NULL) {
        struct dirent *de;
        while ((de = readdir(d)) != NULL) {
            size_t nlen = strlen(de->d_name);
            if (nlen < 7 || strcmp(de->d_name + nlen - 6, ".plist") != 0) {
                continue;
            }
            char ppath[PATH_MAX];
            if (snprintf(ppath, sizeof(ppath), "%s/%s", RW_DDI_DAEMONS_DIR, de->d_name) >= (int)sizeof(ppath)) {
                continue;
            }
            char label[256];
            label[0] = '\0';
            int fd = open(ppath, O_RDONLY | O_CLOEXEC);
            if (fd >= 0) {
                struct stat st;
                if (fstat(fd, &st) == 0 && st.st_size > 0 && st.st_size <= 1024 * 1024) {
                    uint8_t *raw = (uint8_t *)malloc((size_t)st.st_size);
                    if (raw != NULL) {
                        ssize_t r = read(fd, raw, (size_t)st.st_size);
                        if (r == st.st_size) {
                            CFDataRef data = CFDataCreate(kCFAllocatorDefault, raw, (CFIndex)r);
                            if (data != NULL) {
                                CFPropertyListRef pl = CFPropertyListCreateWithData(
                                    kCFAllocatorDefault, data, kCFPropertyListImmutable, NULL, NULL);
                                CFRelease(data);
                                if (pl != NULL) {
                                    if (CFGetTypeID(pl) == CFDictionaryGetTypeID()) {
                                        CFTypeRef lbl_obj = CFDictionaryGetValue((CFDictionaryRef)pl, CFSTR("Label"));
                                        if (lbl_obj != NULL && CFGetTypeID(lbl_obj) == CFStringGetTypeID()) {
                                            (void)CFStringGetCString((CFStringRef)lbl_obj, label, (CFIndex)sizeof(label), kCFStringEncodingUTF8);
                                        }
                                    }
                                    CFRelease(pl);
                                }
                            }
                        }
                        free(raw);
                    }
                }
                close(fd);
            }
            if (label[0] == '\0') {
                snprintf(label, sizeof(label), "%.*s", (int)(nlen - 6), de->d_name);
            }
            char svc_sys[320], svc_usr[320];
            snprintf(svc_sys, sizeof(svc_sys), "system/%s", label);
            snprintf(svc_usr, sizeof(svc_usr), "user/501/%s", label);
            char *argv_bs[] = { (char *)RW_DDI_LAUNCHCTL, "bootout", svc_sys, NULL };
            char *argv_bu[] = { (char *)RW_DDI_LAUNCHCTL, "bootout", svc_usr, NULL };
            (void)rw_spawn_wait(RW_DDI_LAUNCHCTL, argv_bs, -1);
            (void)rw_spawn_wait(RW_DDI_LAUNCHCTL, argv_bu, -1);
            removed++;
        }
        closedir(d);
    }

    char *argv_um_dev[] = { (char *)RW_DDI_UMOUNT_BIN, (char *)RW_DDI_DEV_MP, NULL };
    (void)rw_spawn_wait(RW_DDI_UMOUNT_BIN, argv_um_dev, -1);
    (void)unmount(RW_DDI_DEV_MP, MNT_FORCE);
    if (access(RW_DDI_SYSDEV_MP, F_OK) == 0) {
        char *argv_um_sys[] = { (char *)RW_DDI_UMOUNT_BIN, (char *)RW_DDI_SYSDEV_MP, NULL };
        (void)rw_spawn_wait(RW_DDI_UMOUNT_BIN, argv_um_sys, -1);
        (void)unmount(RW_DDI_SYSDEV_MP, MNT_FORCE);
    }
    usleep(150000);
    printf("rw-ddi-activate: unmounted daemons=%d\n", removed);
    return 0;
}

int main(int argc, char **argv) {
    if (argc >= 2 && strcmp(argv[1], "unmount") == 0) {
        return rw_unmount_daemons_and_mp();
    }
    if (argc == 4 && strcmp(argv[1], "--test-relocate") == 0) {
        int relocated = 0;
        g_ldid_bin = argv[3];
        int rc = rw_walk_relocate(argv[2], 0u, &relocated);
        printf("rw-ddi-activate: test-relocate rc=%d relocated=%d\n", rc, relocated);
        return (rc == 0) ? 0 : 1;
    }

    bool use_dev_mp = (access(RW_DDI_SYSDEV_MP, F_OK) != 0);
    const char *mp = use_dev_mp ? RW_DDI_DEV_MP : RW_DDI_SYSDEV_MP;
    int relocated = 0;
    int daemons = 0;

    if (use_dev_mp) {
        char *argv_um[] = { (char *)RW_DDI_UMOUNT_BIN, (char *)mp, NULL };
        (void)rw_spawn_wait(RW_DDI_UMOUNT_BIN, argv_um, -1);
        if (rw_walk_relocate(RW_DDI_SRC_DIR, 0u, &relocated) != 0) {
            return 1;
        }
    }

    char *argv_bind[] = { (char *)RW_DDI_BINDFS_BIN, (char *)RW_DDI_SRC_DIR, (char *)mp, NULL };
    int brc = rw_spawn_wait(RW_DDI_BINDFS_BIN, argv_bind, -1);
    if (brc != 0) {
        fprintf(stderr, "rw-ddi-activate: nm-bindfs %s -> %s failed (rc=%d)\n",
                RW_DDI_SRC_DIR, mp, brc);
        return 1;
    }

    (void)rw_rewrite_and_bootstrap_daemons(use_dev_mp, &daemons);
    usleep(150000);
    printf("rw-ddi-activate: mount=%s relocated=%d daemons=%d\n", mp, relocated, daemons);
    return 0;
}
