#ifndef RW_OTG_FS_CORE_H
#define RW_OTG_FS_CORE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define RW_OTG_SECTOR_SIZE     512u
#define RW_OTG_MAX_PARTITIONS  8u
#define RW_OTG_MAX_CHAIN_HOPS  65536u
#define RW_OTG_NAME_MAX        256u
#define RW_OTG_MAX_EXPORT_BYTES (64ULL * 1024ULL * 1024ULL) /* 64 MiB cap per exported file */

typedef enum {
    RW_OTG_FS_UNKNOWN = 0,
    RW_OTG_FS_FAT32   = 1,
    RW_OTG_FS_EXFAT   = 2,
} rw_otg_fs_type_t;

typedef struct {
    uint64_t start_lba;
    uint64_t num_sectors;
    uint8_t  mbr_type;
    bool     is_gpt;
} rw_otg_part_t;

typedef struct {
    void *ctx;
    int (*read_sectors)(void *ctx, uint64_t lba, uint32_t count, uint8_t *buf);
    uint64_t total_sectors;
} rw_otg_bdev_t;

typedef struct {
    rw_otg_fs_type_t type;
    uint64_t         part_lba;
    uint32_t         bytes_per_sector;
    uint32_t         sectors_per_cluster;
    uint32_t         cluster_bytes;
    uint32_t         fat_offset_sec;
    uint32_t         fat_size_sec;
    uint32_t         data_offset_sec;    /* relative to part_lba */
    uint32_t         root_cluster;
    uint32_t         cluster_count;
} rw_otg_vol_t;

typedef struct {
    char     name[RW_OTG_NAME_MAX];
    bool     is_dir;
    uint32_t first_cluster;
    uint64_t file_size;
    bool     no_fat_chain;               /* exFAT StreamExtension GeneralSecondaryFlags bit 1 */
} rw_otg_dirent_t;

static inline uint16_t rw_le16(const uint8_t *p) {
    return (uint16_t)p[0] | ((uint16_t)p[1] << 8);
}
static inline uint32_t rw_le32(const uint8_t *p) {
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}
static inline uint64_t rw_le64(const uint8_t *p) {
    return (uint64_t)rw_le32(p) | ((uint64_t)rw_le32(p + 4) << 32);
}

/* Hard COM3 safety guard: refuse Host/OTG switch when a PC USB sink session is active unless explicitly confirmed. */
static inline bool
rw_otg_can_switch_to_host(bool pc_sink_active, int usb_mode, bool confirm_unplug_pc)
{
    if (confirm_unplug_pc) {
        return true;
    }
    if (usb_mode == 0 && pc_sink_active) {
        return false;
    }
    if (pc_sink_active) {
        return false;
    }
    return true;
}

static inline size_t
rw_otg_utf16le_to_utf8(const uint8_t *src, size_t n_units, char *dst, size_t dst_cap)
{
    size_t w = 0u;
    if (dst == NULL || dst_cap == 0u) {
        return 0u;
    }
    for (size_t i = 0u; i < n_units; i++) {
        uint16_t u = rw_le16(src + i * 2u);
        if (u == 0x0000u || u == 0xFFFFu) {
            break;
        }
        uint32_t cp = u;
        if (u >= 0xD800u && u <= 0xDBFFu && i + 1u < n_units) {
            uint16_t u2 = rw_le16(src + (i + 1u) * 2u);
            if (u2 >= 0xDC00u && u2 <= 0xDFFFu) {
                cp = 0x10000u + (((uint32_t)(u - 0xD800u) << 10) | (uint32_t)(u2 - 0xDC00u));
                i++;
            }
        }
        if (cp < 0x80u) {
            if (w + 1u >= dst_cap) break;
            dst[w++] = (char)cp;
        } else if (cp < 0x800u) {
            if (w + 2u >= dst_cap) break;
            dst[w++] = (char)(0xC0u | (cp >> 6));
            dst[w++] = (char)(0x80u | (cp & 0x3Fu));
        } else if (cp < 0x10000u) {
            if (w + 3u >= dst_cap) break;
            dst[w++] = (char)(0xE0u | (cp >> 12));
            dst[w++] = (char)(0x80u | ((cp >> 6) & 0x3Fu));
            dst[w++] = (char)(0x80u | (cp & 0x3Fu));
        } else {
            if (w + 4u >= dst_cap) break;
            dst[w++] = (char)(0xF0u | (cp >> 18));
            dst[w++] = (char)(0x80u | ((cp >> 12) & 0x3Fu));
            dst[w++] = (char)(0x80u | ((cp >> 6) & 0x3Fu));
            dst[w++] = (char)(0x80u | (cp & 0x3Fu));
        }
    }
    dst[w] = '\0';
    return w;
}

static inline int
rw_otg_bdev_read(const rw_otg_bdev_t *bd, uint64_t lba, uint32_t count, uint8_t *buf)
{
    if (bd == NULL || bd->read_sectors == NULL || buf == NULL || count == 0u) {
        return -1;
    }
    if (bd->total_sectors > 0ULL && (lba >= bd->total_sectors || count > bd->total_sectors - lba)) {
        return -2;
    }
    return bd->read_sectors(bd->ctx, lba, count, buf);
}

static inline int
rw_otg_scan_partitions(const rw_otg_bdev_t *bd, rw_otg_part_t *parts, uint32_t max_parts, uint32_t *out_cnt)
{
    uint8_t sec[RW_OTG_SECTOR_SIZE];
    if (out_cnt != NULL) *out_cnt = 0u;
    if (bd == NULL || parts == NULL || max_parts == 0u) {
        return -1;
    }
    if (rw_otg_bdev_read(bd, 0ULL, 1u, sec) != 0) {
        return -2;
    }
    /* Superfloppy check: direct FAT32/exFAT VBR at LBA 0 */
    if (memcmp(sec + 3u, "EXFAT   ", 8u) == 0 || memcmp(sec + 82u, "FAT32   ", 8u) == 0) {
        parts[0].start_lba = 0ULL;
        parts[0].num_sectors = bd->total_sectors;
        parts[0].mbr_type = 0x0Cu;
        parts[0].is_gpt = false;
        if (out_cnt != NULL) *out_cnt = 1u;
        return 0;
    }
    if (rw_le16(sec + 510u) != 0xAA55u) {
        return -3;
    }
    bool has_protective_gpt = false;
    for (int i = 0; i < 4; i++) {
        if (sec[446u + (size_t)i * 16u + 4u] == 0xEEu) {
            has_protective_gpt = true;
            break;
        }
    }
    uint32_t found = 0u;
    if (has_protective_gpt) {
        uint8_t hdr[RW_OTG_SECTOR_SIZE];
        if (rw_otg_bdev_read(bd, 1ULL, 1u, hdr) == 0 && memcmp(hdr, "EFI PART", 8u) == 0) {
            uint64_t part_lba = rw_le64(hdr + 72u);
            uint32_t num_ent = rw_le32(hdr + 80u);
            uint32_t ent_sz = rw_le32(hdr + 84u);
            if (ent_sz >= 128u && ent_sz <= 512u && num_ent <= 256u) {
                uint32_t per_sec = RW_OTG_SECTOR_SIZE / ent_sz;
                uint32_t secs_needed = (num_ent + per_sec - 1u) / per_sec;
                for (uint32_t s = 0u; s < secs_needed && found < max_parts; s++) {
                    uint8_t eb[RW_OTG_SECTOR_SIZE];
                    if (rw_otg_bdev_read(bd, part_lba + s, 1u, eb) != 0) break;
                    for (uint32_t k = 0u; k < per_sec && (s * per_sec + k) < num_ent && found < max_parts; k++) {
                        const uint8_t *e = eb + (size_t)k * ent_sz;
                        bool empty = true;
                        for (int b = 0; b < 16; b++) {
                            if (e[b] != 0u) { empty = false; break; }
                        }
                        if (empty) continue;
                        uint64_t first = rw_le64(e + 32u);
                        uint64_t last = rw_le64(e + 40u);
                        if (first > 0ULL && last >= first) {
                            parts[found].start_lba = first;
                            parts[found].num_sectors = (last - first) + 1ULL;
                            parts[found].mbr_type = 0u;
                            parts[found].is_gpt = true;
                            found++;
                        }
                    }
                }
            }
        }
    } else {
        for (int i = 0; i < 4 && found < max_parts; i++) {
            const uint8_t *e = sec + 446u + (size_t)i * 16u;
            uint8_t t = e[4];
            uint32_t lba = rw_le32(e + 8u);
            uint32_t cnt = rw_le32(e + 12u);
            if (t != 0u && cnt > 0u) {
                parts[found].start_lba = lba;
                parts[found].num_sectors = cnt;
                parts[found].mbr_type = t;
                parts[found].is_gpt = false;
                found++;
            }
        }
    }
    if (out_cnt != NULL) *out_cnt = found;
    return found > 0u ? 0 : -4;
}

static inline int
rw_otg_mount_vol(const rw_otg_bdev_t *bd, uint64_t part_lba, rw_otg_vol_t *vol)
{
    uint8_t vbr[RW_OTG_SECTOR_SIZE];
    if (bd == NULL || vol == NULL) {
        return -1;
    }
    memset(vol, 0, sizeof(*vol));
    if (rw_otg_bdev_read(bd, part_lba, 1u, vbr) != 0) {
        return -2;
    }
    if (rw_le16(vbr + 510u) != 0xAA55u) {
        return -3;
    }
    if (memcmp(vbr + 3u, "EXFAT   ", 8u) == 0) {
        uint8_t bps_shift = vbr[108];
        uint8_t spc_shift = vbr[109];
        if (bps_shift < 9u || bps_shift > 12u || spc_shift > 16u || (bps_shift + spc_shift) > 25u) {
            return -4;
        }
        vol->type = RW_OTG_FS_EXFAT;
        vol->part_lba = part_lba;
        vol->bytes_per_sector = 1u << bps_shift;
        vol->sectors_per_cluster = 1u << spc_shift;
        vol->cluster_bytes = vol->bytes_per_sector * vol->sectors_per_cluster;
        vol->fat_offset_sec = rw_le32(vbr + 80u);
        vol->fat_size_sec = rw_le32(vbr + 84u);
        vol->data_offset_sec = rw_le32(vbr + 88u);
        vol->cluster_count = rw_le32(vbr + 92u);
        vol->root_cluster = rw_le32(vbr + 96u);
        if (vol->root_cluster < 2u || vol->cluster_count == 0u) {
            return -5;
        }
        return 0;
    }
    uint16_t bps = rw_le16(vbr + 11u);
    uint8_t spc = vbr[13];
    uint16_t rsvd = rw_le16(vbr + 14u);
    uint8_t nfats = vbr[16];
    uint32_t fatsz32 = rw_le32(vbr + 36u);
    uint32_t root_clus = rw_le32(vbr + 44u);
    uint32_t tot_sec = rw_le32(vbr + 32u);
    if (bps == RW_OTG_SECTOR_SIZE && spc > 0u && (spc & (spc - 1u)) == 0u &&
        nfats > 0u && fatsz32 > 0u && root_clus >= 2u) {
        uint64_t data_off = (uint64_t)rsvd + (uint64_t)nfats * (uint64_t)fatsz32;
        if (data_off >= tot_sec && tot_sec > 0u) {
            return -6;
        }
        vol->type = RW_OTG_FS_FAT32;
        vol->part_lba = part_lba;
        vol->bytes_per_sector = bps;
        vol->sectors_per_cluster = spc;
        vol->cluster_bytes = bps * spc;
        vol->fat_offset_sec = rsvd;
        vol->fat_size_sec = fatsz32;
        vol->data_offset_sec = (uint32_t)data_off;
        vol->root_cluster = root_clus;
        vol->cluster_count = (tot_sec > data_off) ? ((tot_sec - (uint32_t)data_off) / spc) : 0x0FFFFFF0u;
        return 0;
    }
    return -7;
}

static inline uint64_t
rw_otg_cluster_lba(const rw_otg_vol_t *vol, uint32_t cluster)
{
    if (vol == NULL || cluster < 2u) {
        return 0ULL;
    }
    return vol->part_lba + (uint64_t)vol->data_offset_sec +
           (uint64_t)(cluster - 2u) * (uint64_t)vol->sectors_per_cluster;
}

static inline int
rw_otg_fat_next_cluster(const rw_otg_bdev_t *bd, const rw_otg_vol_t *vol, uint32_t cluster, uint32_t *next_out)
{
    uint8_t sec[RW_OTG_SECTOR_SIZE];
    if (bd == NULL || vol == NULL || next_out == NULL || cluster < 2u) {
        return -1;
    }
    uint64_t byte_off = (uint64_t)cluster * 4ULL;
    uint64_t sec_off = byte_off / RW_OTG_SECTOR_SIZE;
    if (sec_off >= vol->fat_size_sec) {
        return -2;
    }
    uint32_t in_sec = (uint32_t)(byte_off % RW_OTG_SECTOR_SIZE);
    if (rw_otg_bdev_read(bd, vol->part_lba + vol->fat_offset_sec + sec_off, 1u, sec) != 0) {
        return -3;
    }
    uint32_t raw = rw_le32(sec + in_sec);
    if (vol->type == RW_OTG_FS_FAT32) {
        raw &= 0x0FFFFFFFu;
        *next_out = (raw >= 0x0FFFFFF8u || raw < 2u) ? 0u : raw;
    } else {
        *next_out = (raw >= 0xFFFFFFF8u || raw < 2u) ? 0u : raw;
    }
    return 0;
}

static inline void
rw_otg_fat32_decode_83(const uint8_t *ent, char *out, size_t cap)
{
    size_t w = 0u;
    int end = 8;
    while (end > 0 && ent[end - 1] == ' ') end--;
    for (int i = 0; i < end && w + 1u < cap; i++) {
        out[w++] = (char)ent[i];
    }
    int ext = 3;
    while (ext > 0 && ent[8 + ext - 1] == ' ') ext--;
    if (ext > 0 && w + 1u < cap) {
        out[w++] = '.';
        for (int i = 0; i < ext && w + 1u < cap; i++) {
            out[w++] = (char)ent[8 + i];
        }
    }
    out[w] = '\0';
}

static inline int
rw_otg_list_fat32_dir(const rw_otg_bdev_t *bd, const rw_otg_vol_t *vol, uint32_t dir_cluster,
                      rw_otg_dirent_t *out, uint32_t max_out, uint32_t *out_cnt)
{
    uint32_t clus = dir_cluster;
    uint32_t hops = 0u;
    uint32_t count = 0u;
    uint8_t sec[RW_OTG_SECTOR_SIZE];
    char lfn_buf[RW_OTG_NAME_MAX];
    bool have_lfn = false;
    uint8_t lfn_utf16[260 * 2];
    size_t lfn_units = 0u;
    memset(lfn_utf16, 0, sizeof(lfn_utf16));
    memset(lfn_buf, 0, sizeof(lfn_buf));

    while (clus >= 2u && hops < RW_OTG_MAX_CHAIN_HOPS && count < max_out) {
        hops++;
        uint64_t base_lba = rw_otg_cluster_lba(vol, clus);
        for (uint32_t s = 0u; s < vol->sectors_per_cluster; s++) {
            if (rw_otg_bdev_read(bd, base_lba + s, 1u, sec) != 0) {
                return -2;
            }
            for (uint32_t off = 0u; off < RW_OTG_SECTOR_SIZE; off += 32u) {
                const uint8_t *e = sec + off;
                if (e[0] == 0x00u) {
                    if (out_cnt != NULL) *out_cnt = count;
                    return 0;
                }
                if (e[0] == 0xE5u) {
                    have_lfn = false;
                    lfn_units = 0u;
                    continue;
                }
                uint8_t attr = e[11];
                if (attr == 0x0Fu) {
                    /* VFAT LFN entry: sequence 1..20 */
                    uint8_t seq = e[0] & 0x1Fu;
                    if ((e[0] & 0x40u) != 0u) {
                        memset(lfn_utf16, 0, sizeof(lfn_utf16));
                        lfn_units = 0u;
                    }
                    if (seq >= 1u && seq <= 20u) {
                        size_t base = (size_t)(seq - 1u) * 13u;
                        memcpy(lfn_utf16 + base * 2u, e + 1u, 10u);
                        memcpy(lfn_utf16 + (base + 5u) * 2u, e + 14u, 12u);
                        memcpy(lfn_utf16 + (base + 11u) * 2u, e + 28u, 4u);
                        if (base + 13u > lfn_units) {
                            lfn_units = base + 13u;
                        }
                        have_lfn = true;
                    }
                    continue;
                }
                if ((attr & 0x08u) != 0u) {
                    have_lfn = false;
                    continue; /* Volume label */
                }
                rw_otg_dirent_t *de = &out[count];
                memset(de, 0, sizeof(*de));
                if (have_lfn && lfn_units > 0u) {
                    (void)rw_otg_utf16le_to_utf8(lfn_utf16, lfn_units, de->name, sizeof(de->name));
                } else {
                    rw_otg_fat32_decode_83(e, de->name, sizeof(de->name));
                }
                have_lfn = false;
                lfn_units = 0u;
                if (strcmp(de->name, ".") == 0 || strcmp(de->name, "..") == 0) {
                    continue;
                }
                de->is_dir = (attr & 0x10u) != 0u;
                de->first_cluster = ((uint32_t)rw_le16(e + 20u) << 16) | rw_le16(e + 26u);
                de->file_size = rw_le32(e + 28u);
                de->no_fat_chain = false;
                count++;
                if (count >= max_out) break;
            }
            if (count >= max_out) break;
        }
        uint32_t nxt = 0u;
        if (rw_otg_fat_next_cluster(bd, vol, clus, &nxt) != 0 || nxt == clus) {
            break;
        }
        clus = nxt;
    }
    if (out_cnt != NULL) *out_cnt = count;
    return 0;
}

static inline int
rw_otg_list_exfat_dir(const rw_otg_bdev_t *bd, const rw_otg_vol_t *vol, uint32_t dir_cluster,
                      rw_otg_dirent_t *out, uint32_t max_out, uint32_t *out_cnt)
{
    uint32_t clus = dir_cluster;
    uint32_t hops = 0u;
    uint32_t count = 0u;
    uint8_t sec[RW_OTG_SECTOR_SIZE];
    bool in_file = false;
    bool pending_dir = false;
    uint8_t expected_sec = 0u, seen_sec = 0u;
    uint8_t name_len = 0u;
    uint32_t first_clus = 0u;
    uint64_t fsize = 0ULL;
    bool no_fat = false;
    uint8_t utf16_name[256 * 2];
    size_t utf16_units = 0u;
    memset(utf16_name, 0, sizeof(utf16_name));

    while (clus >= 2u && hops < RW_OTG_MAX_CHAIN_HOPS && count < max_out) {
        hops++;
        uint64_t base_lba = rw_otg_cluster_lba(vol, clus);
        for (uint32_t s = 0u; s < vol->sectors_per_cluster; s++) {
            if (rw_otg_bdev_read(bd, base_lba + s, 1u, sec) != 0) {
                return -2;
            }
            for (uint32_t off = 0u; off < RW_OTG_SECTOR_SIZE; off += 32u) {
                const uint8_t *e = sec + off;
                uint8_t etype = e[0];
                if (etype == 0x00u) {
                    if (out_cnt != NULL) *out_cnt = count;
                    return 0;
                }
                if (etype == 0x85u) {
                    in_file = true;
                    expected_sec = e[1];
                    seen_sec = 0u;
                    pending_dir = (rw_le16(e + 4u) & 0x0010u) != 0u;
                    name_len = 0u;
                    first_clus = 0u;
                    fsize = 0ULL;
                    no_fat = false;
                    utf16_units = 0u;
                    memset(utf16_name, 0, sizeof(utf16_name));
                } else if (in_file && etype == 0xC0u) {
                    seen_sec++;
                    no_fat = (e[1] & 0x02u) != 0u;
                    name_len = e[3];
                    first_clus = rw_le32(e + 20u);
                    fsize = rw_le64(e + 24u);
                } else if (in_file && etype == 0xC1u) {
                    seen_sec++;
                    size_t take = 15u;
                    if (utf16_units + take > 255u) {
                        take = 255u - utf16_units;
                    }
                    memcpy(utf16_name + utf16_units * 2u, e + 2u, take * 2u);
                    utf16_units += take;
                    if (seen_sec >= expected_sec && count < max_out) {
                        rw_otg_dirent_t *de = &out[count];
                        memset(de, 0, sizeof(*de));
                        size_t u = (name_len > 0u && name_len <= utf16_units) ? name_len : utf16_units;
                        (void)rw_otg_utf16le_to_utf8(utf16_name, u, de->name, sizeof(de->name));
                        de->is_dir = pending_dir;
                        de->first_cluster = first_clus;
                        de->file_size = fsize;
                        de->no_fat_chain = no_fat;
                        count++;
                        in_file = false;
                    }
                } else if ((etype & 0x80u) != 0u) {
                    in_file = false;
                }
            }
            if (count >= max_out) break;
        }
        uint32_t nxt = 0u;
        if (rw_otg_fat_next_cluster(bd, vol, clus, &nxt) != 0 || nxt == clus) {
            break;
        }
        clus = nxt;
    }
    if (out_cnt != NULL) *out_cnt = count;
    return 0;
}

static inline int
rw_otg_list_dir(const rw_otg_bdev_t *bd, const rw_otg_vol_t *vol, uint32_t dir_cluster,
                rw_otg_dirent_t *out, uint32_t max_out, uint32_t *out_cnt)
{
    if (vol == NULL || bd == NULL || out == NULL || max_out == 0u) {
        return -1;
    }
    if (vol->type == RW_OTG_FS_FAT32) {
        return rw_otg_list_fat32_dir(bd, vol, dir_cluster, out, max_out, out_cnt);
    }
    if (vol->type == RW_OTG_FS_EXFAT) {
        return rw_otg_list_exfat_dir(bd, vol, dir_cluster, out, max_out, out_cnt);
    }
    return -3;
}

static inline int
rw_otg_read_file(const rw_otg_bdev_t *bd, const rw_otg_vol_t *vol, const rw_otg_dirent_t *de,
                 uint8_t *dst, size_t dst_cap, size_t *out_bytes)
{
    if (out_bytes != NULL) *out_bytes = 0u;
    if (bd == NULL || vol == NULL || de == NULL || dst == NULL || de->is_dir) {
        return -1;
    }
    if (de->file_size > RW_OTG_MAX_EXPORT_BYTES || de->file_size > (uint64_t)dst_cap) {
        return -2;
    }
    uint64_t remaining = de->file_size;
    uint32_t clus = de->first_cluster;
    uint32_t hops = 0u;
    size_t written = 0u;
    uint8_t sec[RW_OTG_SECTOR_SIZE];

    while (remaining > 0ULL && clus >= 2u && hops < RW_OTG_MAX_CHAIN_HOPS) {
        hops++;
        uint64_t base_lba = rw_otg_cluster_lba(vol, clus);
        for (uint32_t s = 0u; s < vol->sectors_per_cluster && remaining > 0ULL; s++) {
            if (rw_otg_bdev_read(bd, base_lba + s, 1u, sec) != 0) {
                return -3;
            }
            size_t chunk = (remaining < RW_OTG_SECTOR_SIZE) ? (size_t)remaining : RW_OTG_SECTOR_SIZE;
            memcpy(dst + written, sec, chunk);
            written += chunk;
            remaining -= chunk;
        }
        if (remaining == 0ULL) {
            break;
        }
        if (de->no_fat_chain) {
            clus++;
        } else {
            uint32_t nxt = 0u;
            if (rw_otg_fat_next_cluster(bd, vol, clus, &nxt) != 0 || nxt == clus || nxt == 0u) {
                return -4;
            }
            clus = nxt;
        }
    }
    if (remaining != 0ULL) {
        return -5;
    }
    if (out_bytes != NULL) *out_bytes = written;
    return 0;
}

#endif /* RW_OTG_FS_CORE_H */
