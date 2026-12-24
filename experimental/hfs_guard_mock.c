/* Host simulation only. No device access. Every successful read uses disposable data. */
#include <assert.h>
#include <setjmp.h>
#include <stdint.h>
#include <stddef.h>
#include <stdio.h>
#include <string.h>
#include <sys/types.h>
/* HEADER */
#define S_IFMT 0170000
#define S_IFBLK 0060000
#define S_IFCHR 0020000
#define O_RDONLY 0
#define SYS_ioctl 54
struct stat { unsigned st_mode, st_rdev; };

enum fault {
    VALID, NO_ARG, OTHER_FS, NOT_READY, SYSCTL_FAIL, SHORT_READY, BAD_READY,
    MISSING, WRONG_TYPE, PARENT_MISMATCH, WRONG_MAJOR, WRONG_MINOR, REPLACED,
    BLOCK_OPEN_FAIL, RAW_OPEN_FAIL, FD_MISMATCH, BAD_SIZE, BAD_COUNT, IOCTL_FAIL,
    READ_FAIL, SHORT_READ, SHORT_LAST, BLANK, BAD_SIG, BAD_VERSION, BAD_FLAGS,
    BAD_BLOCK, ZERO_COUNT, SMALL, SHORT_ONE, LONG_ONE, LARGE, OVERFLOW_COUNT,
    JOURNAL_ZERO, JOURNAL_LAST, JOURNAL_OOB, BAD_ALT, ALT_COUNT, ALT_JOURNAL,
    MOUNT_FAIL, NCASES
};
static enum fault fault;
static unsigned mounted, opened, checked;
static FILE *image;
static const char *boot_arg(const char *arg) {
    assert(!strcmp(arg, "var_fs"));
    return fault == NO_ARG ? NULL : fault == OTHER_FS ? "other" : "hfs";
}
static int sysctlbyname(const char *n, uint32_t *v, size_t *len, void *in, size_t sz) {
    assert(!strcmp(n, "kern.redwood.ufs_var_ready") && !in && !sz);
    *v = fault == NOT_READY ? 0 : fault == BAD_READY ? 2 : 1;
    if (fault == SHORT_READY) *len = 1;
    return fault == SYSCTL_FAIL ? -1 : 0;
}
static int lstat(const char *name, struct stat *st) {
    int raw = name[5] == 'r', parent = strstr(name, "_unixnu") != NULL;
    unsigned minor = parent ? 12 : 160, major = raw ? 31 : 21;
    if (parent && raw && fault == PARENT_MISMATCH) minor++;
    if (!parent && raw) {
        if (fault == WRONG_MINOR) minor++;
        if (fault == WRONG_MAJOR || (fault == REPLACED && checked)) major++;
        checked++;
    }
    st->st_mode = raw && fault != WRONG_TYPE ? S_IFCHR : S_IFBLK;
    st->st_rdev = (major << 24) | minor;
    return fault == MISSING ? -1 : 0;
}
static int open(const char *name, int flags, int mode) {
    assert(flags == O_RDONLY && !mode);
    int raw = !strcmp(name, "/dev/rufs_var");
    assert(raw || !strcmp(name, "/dev/ufs_var"));
    if (fault == (raw ? RAW_OPEN_FAIL : BLOCK_OPEN_FAIL)) return -1;
    opened |= 1u << raw;
    return raw;
}
static int close(int fd) {
    assert(opened & (1u << fd));
    opened &= ~(1u << fd);
    return 0;
}
static int fstat(int fd, struct stat *st) {
    st->st_mode = fd ? S_IFCHR : S_IFBLK;
    st->st_rdev = ((fd ? 31u : 21u) << 24) | (fault == FD_MISMATCH ? 159 : 160);
    return 0;
}
static jmp_buf hold;
static long mini_syscall(long op, long fd, long cmd, long ptr, long a, long b, long c) {
    if (op == 111) {
        assert(!fd && !cmd && !ptr && !a && !b && !c);
        longjmp(hold, 1); /* Model the blocking recovery wait without suspending a process. */
    }
    assert(op == SYS_ioctl && (opened & (1u << fd)) && !a && !b && !c);
    if (cmd == 0x40046418) *(uint32_t *)ptr = fault == BAD_SIZE ? 512 : 4096;
    else {
        assert(cmd == 0x40086419);
        *(uint64_t *)ptr = fault == BAD_COUNT && fd ? 26214399 : 26214400;
    }
    return fault == IOCTL_FAIL ? -1 : 0;
}
static ssize_t pread(int fd, void *dst, size_t length, uint64_t offset) {
    assert(fd == 1 && opened == 3 && length == 4096);
    assert(offset == 0 || offset == 107374182400ULL - 4096);
    if (fault == READ_FAIL) return -1;
    assert(fseek(image, offset ? 4096 : 0, SEEK_SET) == 0);
    if (fault == SHORT_READ || (fault == SHORT_LAST && offset)) length--;
    return (ssize_t)fread(dst, 1, length, image);
}
static int mount_ufs_var_hfs(void) {
    mounted++;
    return fault != MOUNT_FAIL;
}
/* GUARD */
#define printf(...) ((void)0)
static int try_start(void) {
    int var_hfs_active, hfs_fresh = -1;
    if (setjmp(hold)) return 0;
    /* GATE */
    assert(!hfs_fresh && var_hfs_active);
    return 1;
}
#undef printf
static void put(uint8_t *p, uint32_t n) {
    for (int i = 0; i < 4; i++) p[i] = (uint8_t)(n >> (24 - 8*i));
}
int main(void) {
    uint8_t data[8192], after[8192];
    for (fault = VALID; fault < NCASES; fault++) {
        mounted = checked = 0;
        memset(data, 0, sizeof(data));
        uint8_t *vh = data + 1024, *alt = data + 8192 - 1024;
        put(vh, 0x48580005); put(vh+4, 0x2000); put(vh+12, 1);
        put(vh+40, 4096); put(vh+44, 26214400);
        switch (fault) {
        case BLANK: memset(vh, 0, 512); break;
        case BAD_SIG: put(vh, 0x482b0004); break;
        case BAD_VERSION: put(vh, 0x48580004); break;
        case BAD_FLAGS: put(vh+4, 0); break;
        case BAD_BLOCK: put(vh+40, 512); break;
        case ZERO_COUNT: put(vh+44, 0); break;
        case SMALL: put(vh+44, 18u*262144u); break;
        case SHORT_ONE: put(vh+44, 26214399); break;
        case LONG_ONE: put(vh+44, 26214401); break;
        case LARGE: put(vh+44, 101u*262144u); break;
        case OVERFLOW_COUNT: put(vh+44, UINT32_MAX); break;
        case JOURNAL_ZERO: put(vh+12, 0); break;
        case JOURNAL_LAST: put(vh+12, 26214399); break;
        case JOURNAL_OOB: put(vh+12, 26214400); break;
        default: break;
        }
        memcpy(alt, vh, 512);
        if (fault == BAD_ALT) put(alt, 0);
        if (fault == ALT_COUNT) put(alt+44, 26214399);
        if (fault == ALT_JOURNAL) put(alt+12, 2);
        image = tmpfile();
        assert(image && fwrite(data, 1, sizeof(data), image) == sizeof(data));
        int result = try_start();
        assert(!opened && result == (fault == VALID));
        assert(mounted == (unsigned)(fault == VALID || fault == MOUNT_FAIL));
        rewind(image);
        assert(fread(after, 1, sizeof(after), image) == sizeof(after));
        assert(!memcmp(data, after, sizeof(data)) && fgetc(image) == EOF);
        fclose(image);
    }
    printf("PASS: %d cases, no fixture changes, no format or repair calls\n", NCASES);
}
