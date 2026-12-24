/*
 * nx_clamp_slot_a.c — Standalone static AArch64 Linux helper for NX789J (SM8750).
 *
 * Strictly mirrors scripts/host/slot_retry.py single_trial():
 *   1. Verifies /dev/block/by-name/boot_a resolves to /dev/block/sde* (LUN 4 ONLY, NEVER sdf/LUN 5).
 *   2. Reads Primary GPT (LBA 0..5, 6 x 4096 B) & Backup GPT (LBA N-5..N-1, 5 x 4096 B) of /dev/block/sde.
 *   3. Validates EFI PART signature, revision, header CRC32, partition array CRC32, and bounds.
 *   4. Verifies boot_b has SUCCESSFUL=1 (bit 54) and UNBOOTABLE=0 (bit 55) so fallback is guaranteed.
 *   5. Verifies boot_a has ACTIVE=1 (bit 50), SUCCESSFUL=0, UNBOOTABLE=0, tries >= 1.
 *   6. Clamps ONLY boot_a tries (bits 53:51) to 1 on both Primary & Backup GPT, updates CRCs,
 *      writes back with fsync, and verifies 100% byte-for-byte readback.
 */
#include <stdint.h>
#include <stddef.h>

#define SECTOR 4096U
#define PRI_SECTORS 6U
#define BAK_SECTORS 5U
#define AT_FDCWD (-100)
#define O_RDWR 2
#define BLKGETSIZE64 0x80081272UL

#define SYS_readlinkat 78
#define SYS_openat     56
#define SYS_close      57
#define SYS_pread64    67
#define SYS_pwrite64   68
#define SYS_write      64
#define SYS_fsync      82
#define SYS_ioctl      29
#define SYS_exit_group 94

static inline long sys1(long n, long a0) {
    register long x0 __asm__("x0") = a0;
    register long x8 __asm__("x8") = n;
    __asm__ volatile("svc #0" : "+r"(x0) : "r"(x8) : "memory");
    return x0;
}
static inline long sys3(long n, long a0, long a1, long a2) {
    register long x0 __asm__("x0") = a0;
    register long x1 __asm__("x1") = a1;
    register long x2 __asm__("x2") = a2;
    register long x8 __asm__("x8") = n;
    __asm__ volatile("svc #0" : "+r"(x0) : "r"(x1), "r"(x2), "r"(x8) : "memory");
    return x0;
}
static inline long sys4(long n, long a0, long a1, long a2, long a3) {
    register long x0 __asm__("x0") = a0;
    register long x1 __asm__("x1") = a1;
    register long x2 __asm__("x2") = a2;
    register long x3 __asm__("x3") = a3;
    register long x8 __asm__("x8") = n;
    __asm__ volatile("svc #0" : "+r"(x0) : "r"(x1), "r"(x2), "r"(x3), "r"(x8) : "memory");
    return x0;
}

static void puts_err(const char *s) {
    size_t n = 0;
    while (s[n]) n++;
    sys3(SYS_write, 2, (long)s, (long)n);
}
static void puts_out(const char *s) {
    size_t n = 0;
    while (s[n]) n++;
    sys3(SYS_write, 1, (long)s, (long)n);
}
static void die(const char *msg) {
    puts_err("nx_clamp_slot_a: FAIL: ");
    puts_err(msg);
    puts_err("\n");
    sys1(SYS_exit_group, 1);
    __builtin_unreachable();
}

static uint32_t rd32(const uint8_t *p) {
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}
static uint64_t rd64(const uint8_t *p) {
    return (uint64_t)rd32(p) | ((uint64_t)rd32(p + 4) << 32);
}
static void wr32(uint8_t *p, uint32_t v) {
    p[0] = (uint8_t)(v & 0xff);
    p[1] = (uint8_t)((v >> 8) & 0xff);
    p[2] = (uint8_t)((v >> 16) & 0xff);
    p[3] = (uint8_t)((v >> 24) & 0xff);
}
static void wr64(uint8_t *p, uint64_t v) {
    wr32(p, (uint32_t)(v & 0xffffffffU));
    wr32(p + 4, (uint32_t)(v >> 32));
}

static uint32_t crc32_calc(const uint8_t *buf, size_t len) {
    uint32_t crc = 0xffffffffU;
    for (size_t i = 0; i < len; i++) {
        crc ^= buf[i];
        for (int b = 0; b < 8; b++) {
            uint32_t mask = -(crc & 1U);
            crc = (crc >> 1) ^ (0xedb88320U & mask);
        }
    }
    return ~crc;
}

static int mem_eq(const uint8_t *a, const uint8_t *b, size_t n) {
    for (size_t i = 0; i < n; i++) if (a[i] != b[i]) return 0;
    return 1;
}
static int is_zero16(const uint8_t *p) {
    for (int i = 0; i < 16; i++) if (p[i]) return 0;
    return 1;
}
static int utf16_eq_ascii(const uint8_t *u16, size_t u16_bytes, const char *asc) {
    size_t i = 0;
    while (asc[i]) {
        if ((i + 1) * 2 > u16_bytes) return 0;
        if (u16[i * 2] != (uint8_t)asc[i] || u16[i * 2 + 1] != 0) return 0;
        i++;
    }
    if ((i + 1) * 2 <= u16_bytes) {
        if (u16[i * 2] != 0 || u16[i * 2 + 1] != 0) return 0;
    }
    return 1;
}

static int pread_full(int fd, uint8_t *buf, size_t len, uint64_t off) {
    size_t done = 0;
    while (done < len) {
        long r = sys4(SYS_pread64, fd, (long)(buf + done), (long)(len - done), (long)(off + done));
        if (r <= 0) return -1;
        done += (size_t)r;
    }
    return 0;
}
static int pwrite_full(int fd, const uint8_t *buf, size_t len, uint64_t off) {
    size_t done = 0;
    while (done < len) {
        long r = sys4(SYS_pwrite64, fd, (long)(buf + done), (long)(len - done), (long)(off + done));
        if (r <= 0) return -1;
        done += (size_t)r;
    }
    return 0;
}

static void clamp_gpt(uint8_t *raw, size_t raw_len, uint64_t first_lba, uint64_t exp_hdr_lba) {
    if (exp_hdr_lba < first_lba) die("hdr_lba < first_lba");
    uint64_t ho = (exp_hdr_lba - first_lba) * SECTOR;
    if (ho + SECTOR > raw_len) die("hdr offset out of range");

    const uint8_t *h = raw + ho;
    const uint8_t magic[8] = {'E','F','I',' ','P','A','R','T'};
    if (!mem_eq(h, magic, 8)) die("bad EFI PART magic");
    if (rd32(h + 8) != 0x00010000U) die("bad GPT rev");
    uint32_t hsz = rd32(h + 12);
    if (hsz < 92 || hsz > SECTOR) die("bad GPT header size");
    uint32_t old_hcrc = rd32(h + 16);
    if (rd64(h + 24) != exp_hdr_lba) die("my_lba mismatch");

    uint8_t htmp[SECTOR];
    for (uint32_t i = 0; i < hsz; i++) htmp[i] = h[i];
    wr32(htmp + 16, 0);
    if (crc32_calc(htmp, hsz) != old_hcrc) die("GPT header CRC mismatch");

    uint64_t first_usable = rd64(h + 40);
    uint64_t last_usable  = rd64(h + 48);
    uint64_t ent_lba      = rd64(h + 72);
    uint32_t num_ent      = rd32(h + 80);
    uint32_t ent_sz       = rd32(h + 84);
    uint32_t old_ecrc     = rd32(h + 88);

    if (num_ent > 1024 || ent_sz != 128) die("unexpected GPT entry layout");
    if (ent_lba < first_lba) die("entries LBA < first_lba");
    uint64_t to = (ent_lba - first_lba) * SECTOR;
    uint64_t ts = (uint64_t)num_ent * ent_sz;
    if (to + ts > raw_len) die("entries out of range");
    if (crc32_calc(raw + to, (size_t)ts) != old_ecrc) die("GPT entry CRC mismatch");

    int found_a = 0, found_b = 0;
    uint64_t a_off = 0, a_attr = 0, b_attr = 0;
    for (uint32_t i = 0; i < num_ent; i++) {
        uint64_t eoff = to + (uint64_t)i * ent_sz;
        const uint8_t *e = raw + eoff;
        if (is_zero16(e)) continue;
        uint64_t st = rd64(e + 32);
        uint64_t en = rd64(e + 40);
        if (st < first_usable || st > en || en > last_usable) die("entry LBA out of bounds");
        if (utf16_eq_ascii(e + 56, 72, "boot_a")) {
            if (found_a) die("duplicate boot_a");
            found_a = 1;
            a_off = eoff;
            a_attr = rd64(e + 48);
        } else if (utf16_eq_ascii(e + 56, 72, "boot_b")) {
            if (found_b) die("duplicate boot_b");
            found_b = 1;
            b_attr = rd64(e + 48);
        }
    }
    if (!found_a || !found_b) die("missing boot_a or boot_b");

    /* Guard 1: boot_b MUST be SUCCESSFUL (bit 54) and NOT UNBOOTABLE (bit 55) */
    if (!(b_attr & (1ULL << 54)) || (b_attr & (1ULL << 55)))
        die("boot_b lacks SUCCESSFUL bit - refusing to arm Slot A");

    /* Guard 2: boot_a MUST be freshly active (bit 50=1, bit 54=0, bit 55=0, tries>=1) */
    if (!(a_attr & (1ULL << 50)) || (a_attr & ((1ULL << 54) | (1ULL << 55))))
        die("boot_a is not a fresh active trial");
    uint64_t tries = (a_attr >> 51) & 7ULL;
    if (tries < 1ULL) die("boot_a tries == 0");

    /* Clamp ONLY boot_a retry count (bits 53:51) to 1 */
    uint64_t new_a_attr = (a_attr & ~(7ULL << 51)) | (1ULL << 51);
    wr64(raw + a_off + 48, new_a_attr);

    uint32_t new_ecrc = crc32_calc(raw + to, (size_t)ts);
    wr32(raw + ho + 88, new_ecrc);
    wr32(raw + ho + 16, 0);
    uint32_t new_hcrc = crc32_calc(raw + ho, hsz);
    wr32(raw + ho + 16, new_hcrc);
}

static uint8_t pri_buf[PRI_SECTORS * SECTOR];
static uint8_t bak_buf[BAK_SECTORS * SECTOR];
static uint8_t rb_pri[PRI_SECTORS * SECTOR];
static uint8_t rb_bak[BAK_SECTORS * SECTOR];

void _start(void) {
    /* Strict hardware guard: resolve boot_a's parent block disk and verify its
     * sysfs SCSI LUN address ends with "/0:0:0:4" (physical UFS LUN 4 ONLY, NEVER LUN 5!). */
    char linkbuf[128];
    long lr = sys4(SYS_readlinkat, AT_FDCWD, (long)"/dev/block/by-name/boot_a", (long)linkbuf, sizeof(linkbuf) - 1);
    if (lr <= 0) die("readlink boot_a failed");
    linkbuf[lr] = 0;

    const char *pfx = "/dev/block/sd";
    for (int i = 0; pfx[i]; i++) {
        if (linkbuf[i] != pfx[i]) die("boot_a is NOT on /dev/block/sd*");
    }
    /* Extract parent disk name, e.g. "sde" or "sdf" from "/dev/block/sdf12" */
    char disk[32];
    size_t di = 0;
    for (size_t i = 11; linkbuf[i] && di < sizeof(disk) - 1; i++) {
        if (linkbuf[i] >= '0' && linkbuf[i] <= '9') break;
        disk[di++] = linkbuf[i];
    }
    disk[di] = 0;
    if (di < 3) die("failed to parse parent disk name");

    /* Build "/sys/block/<disk>/device" and verify symlink ends with ":0:0:4" (UFS LUN 4) */
    char syspath[96];
    const char *s1 = "/sys/block/";
    const char *s2 = "/device";
    size_t sp = 0;
    for (size_t i = 0; s1[i]; i++) syspath[sp++] = s1[i];
    for (size_t i = 0; disk[i]; i++) syspath[sp++] = disk[i];
    for (size_t i = 0; s2[i]; i++) syspath[sp++] = s2[i];
    syspath[sp] = 0;

    char scsibuf[256];
    long sr = sys4(SYS_readlinkat, AT_FDCWD, (long)syspath, (long)scsibuf, sizeof(scsibuf) - 1);
    if (sr < 7) die("readlink /sys/block/<disk>/device failed");
    scsibuf[sr] = 0;
    const char *want_lun4 = "/0:0:0:4";
    size_t wl = 8;
    if ((size_t)sr < wl) die("scsi path too short");
    for (size_t i = 0; i < wl; i++) {
        if (scsibuf[(size_t)sr - wl + i] != want_lun4[i])
            die("SAFETY BLOCK: boot_a parent disk is NOT physical UFS LUN 4 (0:0:0:4)");
    }

    /* Build "/dev/block/<disk>" */
    char devpath[64];
    const char *dp = "/dev/block/";
    size_t dpos = 0;
    for (size_t i = 0; dp[i]; i++) devpath[dpos++] = dp[i];
    for (size_t i = 0; disk[i]; i++) devpath[dpos++] = disk[i];
    devpath[dpos] = 0;

    int fd = (int)sys4(SYS_openat, AT_FDCWD, (long)devpath, O_RDWR, 0);
    if (fd < 0) die("open LUN 4 disk failed (need root)");

    uint64_t dev_bytes = 0;
    if (sys3(SYS_ioctl, fd, (long)BLKGETSIZE64, (long)&dev_bytes) < 0)
        die("BLKGETSIZE64 failed");
    if (dev_bytes == 0 || (dev_bytes % SECTOR) != 0)
        die("unexpected sde sector alignment");
    uint64_t total_lba = dev_bytes / SECTOR;
    if (total_lba < 64) die("sde too small");

    if (pread_full(fd, pri_buf, sizeof(pri_buf), 0) < 0) die("read primary GPT failed");
    if (pread_full(fd, bak_buf, sizeof(bak_buf), (total_lba - BAK_SECTORS) * SECTOR) < 0)
        die("read backup GPT failed");

    clamp_gpt(pri_buf, sizeof(pri_buf), 0, 1);
    clamp_gpt(bak_buf, sizeof(bak_buf), total_lba - BAK_SECTORS, total_lba - 1);

    if (pwrite_full(fd, pri_buf, sizeof(pri_buf), 0) < 0) die("write primary GPT failed");
    if (pwrite_full(fd, bak_buf, sizeof(bak_buf), (total_lba - BAK_SECTORS) * SECTOR) < 0)
        die("write backup GPT failed");
    if (sys1(SYS_fsync, fd) < 0) die("fsync failed");

    /* 100% byte-for-byte readback verification */
    if (pread_full(fd, rb_pri, sizeof(rb_pri), 0) < 0) die("readback primary GPT failed");
    if (pread_full(fd, rb_bak, sizeof(rb_bak), (total_lba - BAK_SECTORS) * SECTOR) < 0)
        die("readback backup GPT failed");
    if (!mem_eq(pri_buf, rb_pri, sizeof(pri_buf))) die("primary GPT readback mismatch");
    if (!mem_eq(bak_buf, rb_bak, sizeof(bak_buf))) die("backup GPT readback mismatch");

    sys1(SYS_close, fd);
    puts_out("NX_CLAMP_SLOT_A_TRIES_1_VERIFIED_OK\n");
    sys1(SYS_exit_group, 0);
    __builtin_unreachable();
}
