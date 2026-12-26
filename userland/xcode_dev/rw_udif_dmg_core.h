/*
 * rw_udif_dmg_core.h -- Streaming Apple UDIF (.dmg) -> raw APFS image extractor.
 *
 * Supports:
 *   - Raw APFS containers ("NXSB" magic at offset 0x20)
 *   - GPT-wrapped raw APFS images ("EFI PART" at sector 1)
 *   - Apple UDIF images ("koly" 512-byte trailer + XML <key>blkx</key> "mish"
 *     chunk tables: ZERO, RAW, IGNORE, ADC, ZLIB, and runtime-dlopened
 *     libcompression LZFSE/LZMA on Darwin).
 *
 * Pure C11, host-testable under ASan+UBSan, bounded RAM (< 8 MiB working buffers).
 */
#ifndef RW_UDIF_DMG_CORE_H
#define RW_UDIF_DMG_CORE_H

#if defined(__linux__) && !defined(_POSIX_C_SOURCE) && !defined(_GNU_SOURCE)
#define _POSIX_C_SOURCE 200809L
#endif

#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>
#include <zlib.h>

#define RW_UDIF_SECTOR         512u
#define RW_UDIF_KOLY_SIZE      512u
#define RW_UDIF_MAX_XML_BYTES  (16u * 1024u * 1024u)
#define RW_UDIF_MAX_MISH_BYTES (16u * 1024u * 1024u)
#define RW_UDIF_MAX_CHUNKS     (262144u)
#define RW_UDIF_MAX_OUT_BYTES  (2ULL * 1024ULL * 1024ULL * 1024ULL)
#define RW_UDIF_MAX_CHUNK_OUT  (64u * 1024u * 1024u)

#define RW_UDIF_CHUNK_ZERO     0x00000000u
#define RW_UDIF_CHUNK_RAW      0x00000001u
#define RW_UDIF_CHUNK_IGNORE   0x00000002u
#define RW_UDIF_CHUNK_COMMENT  0x7FFFFFFEu
#define RW_UDIF_CHUNK_ADC      0x80000004u
#define RW_UDIF_CHUNK_ZLIB     0x80000005u
#define RW_UDIF_CHUNK_LZFSE    0x80000007u
#define RW_UDIF_CHUNK_LZMA     0x80000008u
#define RW_UDIF_CHUNK_LAST     0xFFFFFFFFu

#define RW_UDIF_ALREADY_RAW    1

struct rw_udif_chunk {
    uint32_t type;
    uint64_t rel_sector;
    uint64_t sector_cnt;
    uint64_t in_off;
    uint64_t in_len;
};

struct rw_udif_mish {
    uint64_t first_sector;
    uint64_t sector_count;
    uint64_t data_off;
    uint32_t nchunks;
    struct rw_udif_chunk *chunks;
};

static inline uint32_t rw_udif_be32(const uint8_t *p) {
    return ((uint32_t)p[0] << 24) |
           ((uint32_t)p[1] << 16) |
           ((uint32_t)p[2] << 8) |
           (uint32_t)p[3];
}

static inline uint64_t rw_udif_be64(const uint8_t *p) {
    return ((uint64_t)rw_udif_be32(p) << 32) | (uint64_t)rw_udif_be32(p + 4);
}

static inline uint32_t rw_udif_le32(const uint8_t *p) {
    return (uint32_t)p[0] |
           ((uint32_t)p[1] << 8) |
           ((uint32_t)p[2] << 16) |
           ((uint32_t)p[3] << 24);
}

static inline uint64_t rw_udif_le64(const uint8_t *p) {
    return (uint64_t)rw_udif_le32(p) | ((uint64_t)rw_udif_le32(p + 4) << 32);
}

static inline int rw_udif_pread_all(int fd, uint64_t off, void *buf, size_t len) {
    uint8_t *p = (uint8_t *)buf;
    size_t done = 0;
    while (done < len) {
        ssize_t n = pread(fd, p + done, len - done, (off_t)(off + done));
        if (n < 0) {
            if (errno == EINTR) continue;
            return -errno;
        }
        if (n == 0) {
            return -EIO;
        }
        done += (size_t)n;
    }
    return 0;
}

static inline int rw_udif_pwrite_all(int fd, uint64_t off, const void *buf, size_t len) {
    const uint8_t *p = (const uint8_t *)buf;
    size_t done = 0;
    while (done < len) {
        ssize_t n = pwrite(fd, p + done, len - done, (off_t)(off + done));
        if (n < 0) {
            if (errno == EINTR) continue;
            return -errno;
        }
        if (n == 0) {
            return -EIO;
        }
        done += (size_t)n;
    }
    return 0;
}

static inline int rw_udif_b64_val(unsigned char c) {
    if (c >= 'A' && c <= 'Z') return (int)(c - 'A');
    if (c >= 'a' && c <= 'z') return (int)(c - 'a') + 26;
    if (c >= '0' && c <= '9') return (int)(c - '0') + 52;
    if (c == '+') return 62;
    if (c == '/') return 63;
    return -1;
}

static inline int rw_udif_b64_decode(const char *src, size_t src_len, uint8_t **out_buf, size_t *out_len) {
    if (src == NULL || out_buf == NULL || out_len == NULL) {
        return -EINVAL;
    }
    size_t cap = (src_len / 4u + 1u) * 3u;
    if (cap == 0 || cap > RW_UDIF_MAX_MISH_BYTES) {
        return -EFBIG;
    }
    uint8_t *dst = (uint8_t *)malloc(cap);
    if (dst == NULL) {
        return -ENOMEM;
    }
    size_t o = 0;
    uint32_t acc = 0;
    int bits = 0;
    for (size_t i = 0; i < src_len; i++) {
        unsigned char c = (unsigned char)src[i];
        if (c == ' ' || c == '\t' || c == '\r' || c == '\n') {
            continue;
        }
        if (c == '=') {
            break;
        }
        int v = rw_udif_b64_val(c);
        if (v < 0) {
            free(dst);
            return -EINVAL;
        }
        acc = (acc << 6) | (uint32_t)v;
        bits += 6;
        if (bits >= 8) {
            bits -= 8;
            if (o >= cap) {
                free(dst);
                return -EFBIG;
            }
            dst[o++] = (uint8_t)((acc >> bits) & 0xFFu);
        }
    }
    *out_buf = dst;
    *out_len = o;
    return 0;
}

static inline int rw_udif_adc_decompress(const uint8_t *src, size_t src_len, uint8_t *dst, size_t dst_cap, size_t *out_len) {
    size_t i = 0;
    size_t o = 0;
    while (i < src_len && o < dst_cap) {
        uint8_t b = src[i];
        if (b & 0x80u) {
            size_t n = (size_t)(b & 0x7Fu) + 1u;
            if (i + 1u + n > src_len || o + n > dst_cap) {
                return -EIO;
            }
            memcpy(dst + o, src + i + 1u, n);
            i += 1u + n;
            o += n;
        } else if (b & 0x40u) {
            if (i + 3u > src_len) {
                return -EIO;
            }
            size_t n = (size_t)(b & 0x3Fu) + 4u;
            size_t dist = ((size_t)src[i + 1u] << 8) | (size_t)src[i + 2u];
            if (dist + 1u > o || o + n > dst_cap) {
                return -EIO;
            }
            for (size_t k = 0; k < n; k++) {
                dst[o] = dst[o - dist - 1u];
                o++;
            }
            i += 3u;
        } else {
            if (i + 2u > src_len) {
                return -EIO;
            }
            size_t n = ((size_t)(b & 0x3Cu) >> 2) + 3u;
            size_t dist = (((size_t)(b & 0x03u)) << 8) | (size_t)src[i + 1u];
            if (dist + 1u > o || o + n > dst_cap) {
                return -EIO;
            }
            for (size_t k = 0; k < n; k++) {
                dst[o] = dst[o - dist - 1u];
                o++;
            }
            i += 2u;
        }
    }
    *out_len = o;
    return 0;
}

static inline int rw_udif_libcompression_decode(uint32_t algo,
                                                const uint8_t *src, size_t src_len,
                                                uint8_t *dst, size_t dst_cap, size_t *out_len) {
    typedef size_t (*comp_dec_fn_t)(uint8_t *, size_t, const uint8_t *, size_t, void *, int);
    static comp_dec_fn_t fn = NULL;
    static int probed = 0;
    if (!probed) {
        probed = 1;
        void *h = dlopen("/usr/lib/libcompression.dylib", RTLD_LAZY);
        if (h != NULL) {
            fn = (comp_dec_fn_t)dlsym(h, "compression_decode_buffer");
        }
    }
    if (fn == NULL) {
        return -ENOTSUP;
    }
    size_t got = fn(dst, dst_cap, src, src_len, NULL, (int)algo);
    if (got == 0) {
        return -EIO;
    }
    *out_len = got;
    return 0;
}

static inline int rw_udif_parse_mish(const uint8_t *blob, size_t len, uint64_t data_fork_off, struct rw_udif_mish *out) {
    memset(out, 0, sizeof(*out));
    if (len < 0xCCu || memcmp(blob, "mish", 4) != 0) {
        return -EINVAL;
    }
    uint64_t first_sector = rw_udif_be64(blob + 8);
    uint64_t sector_count = rw_udif_be64(blob + 16);
    uint64_t data_off = rw_udif_be64(blob + 24);
    uint32_t nchunks = rw_udif_be32(blob + 0xC8);
    if (nchunks == 0 || nchunks > RW_UDIF_MAX_CHUNKS) {
        return -EINVAL;
    }
    if ((size_t)0xCCu + (size_t)nchunks * 40u > len) {
        return -EINVAL;
    }
    struct rw_udif_chunk *arr = (struct rw_udif_chunk *)calloc(nchunks, sizeof(*arr));
    if (arr == NULL) {
        return -ENOMEM;
    }
    uint32_t kept = 0;
    for (uint32_t i = 0; i < nchunks; i++) {
        const uint8_t *e = blob + 0xCCu + (size_t)i * 40u;
        uint32_t t = rw_udif_be32(e);
        uint64_t csec = rw_udif_be64(e + 8);
        uint64_t ccnt = rw_udif_be64(e + 16);
        uint64_t coff = rw_udif_be64(e + 24);
        uint64_t clen = rw_udif_be64(e + 32);
        if (t == RW_UDIF_CHUNK_LAST || t == RW_UDIF_CHUNK_COMMENT) {
            continue;
        }
        arr[kept].type = t;
        arr[kept].rel_sector = csec;
        arr[kept].sector_cnt = ccnt;
        arr[kept].in_off = data_fork_off + data_off + coff;
        arr[kept].in_len = clen;
        kept++;
    }
    out->first_sector = first_sector;
    out->sector_count = sector_count;
    out->data_off = data_off;
    out->nchunks = kept;
    out->chunks = arr;
    return 0;
}

static inline void rw_udif_free_mish(struct rw_udif_mish *m) {
    if (m != NULL) {
        free(m->chunks);
        m->chunks = NULL;
        m->nchunks = 0;
    }
}

static inline int rw_udif_decompress_chunk(int in_fd, const struct rw_udif_chunk *c, uint8_t *dst, size_t dst_cap, size_t *out_len) {
    if (c->in_len > RW_UDIF_MAX_CHUNK_OUT) {
        return -EFBIG;
    }
    if (c->type == RW_UDIF_CHUNK_RAW) {
        if (c->in_len > dst_cap) {
            return -EFBIG;
        }
        int rc = rw_udif_pread_all(in_fd, c->in_off, dst, (size_t)c->in_len);
        if (rc != 0) return rc;
        *out_len = (size_t)c->in_len;
        return 0;
    }
    uint8_t *src = (uint8_t *)malloc((size_t)(c->in_len > 0 ? c->in_len : 1u));
    if (src == NULL) {
        return -ENOMEM;
    }
    int rc = rw_udif_pread_all(in_fd, c->in_off, src, (size_t)c->in_len);
    if (rc != 0) {
        free(src);
        return rc;
    }
    if (c->type == RW_UDIF_CHUNK_ZLIB) {
        uLongf dlen = (uLongf)dst_cap;
        int zrc = uncompress(dst, &dlen, src, (uLong)c->in_len);
        free(src);
        if (zrc != Z_OK) {
            return -EIO;
        }
        *out_len = (size_t)dlen;
        return 0;
    }
    if (c->type == RW_UDIF_CHUNK_ADC) {
        rc = rw_udif_adc_decompress(src, (size_t)c->in_len, dst, dst_cap, out_len);
        free(src);
        return rc;
    }
    if (c->type == RW_UDIF_CHUNK_LZFSE) {
        /* COMPRESSION_LZFSE = 0x801 */
        rc = rw_udif_libcompression_decode(0x801u, src, (size_t)c->in_len, dst, dst_cap, out_len);
        free(src);
        return rc;
    }
    if (c->type == RW_UDIF_CHUNK_LZMA) {
        /* COMPRESSION_LZMA = 0x306 */
        rc = rw_udif_libcompression_decode(0x306u, src, (size_t)c->in_len, dst, dst_cap, out_len);
        free(src);
        return rc;
    }
    free(src);
    return -ENOTSUP;
}

static inline int rw_udif_mish_has_apfs_magic(int in_fd, const struct rw_udif_mish *m) {
    if (m->nchunks == 0 || m->sector_count < 1u) {
        return 0;
    }
    for (uint32_t i = 0; i < m->nchunks; i++) {
        const struct rw_udif_chunk *c = &m->chunks[i];
        if (c->rel_sector != 0u || c->sector_cnt == 0u) {
            continue;
        }
        if (c->type == RW_UDIF_CHUNK_ZERO || c->type == RW_UDIF_CHUNK_IGNORE) {
            return 0;
        }
        uint64_t expected = c->sector_cnt * RW_UDIF_SECTOR;
        if (expected < 36u || expected > RW_UDIF_MAX_CHUNK_OUT) {
            return 0;
        }
        uint8_t *buf = (uint8_t *)malloc((size_t)expected);
        if (buf == NULL) {
            return 0;
        }
        size_t got = 0;
        int rc = rw_udif_decompress_chunk(in_fd, c, buf, (size_t)expected, &got);
        int is_apfs = (rc == 0 && got >= 36u && memcmp(buf + 32, "NXSB", 4) == 0);
        free(buf);
        return is_apfs;
    }
    return 0;
}

static inline int rw_udif_write_mish(int in_fd, const struct rw_udif_mish *m, const char *out_path) {
    uint64_t total_bytes = m->sector_count * RW_UDIF_SECTOR;
    if (total_bytes == 0 || total_bytes > RW_UDIF_MAX_OUT_BYTES) {
        return -EFBIG;
    }
    int out_fd = open(out_path, O_RDWR | O_CREAT | O_TRUNC | O_CLOEXEC, 0644);
    if (out_fd < 0) {
        return -errno;
    }
    if (ftruncate(out_fd, (off_t)total_bytes) != 0) {
        int e = -errno;
        close(out_fd);
        unlink(out_path);
        return e;
    }
    uint8_t *buf = NULL;
    size_t buf_cap = 0;
    for (uint32_t i = 0; i < m->nchunks; i++) {
        const struct rw_udif_chunk *c = &m->chunks[i];
        if (c->sector_cnt == 0 ||
            c->rel_sector > m->sector_count ||
            c->sector_cnt > m->sector_count - c->rel_sector) {
            free(buf);
            close(out_fd);
            unlink(out_path);
            return -EINVAL;
        }
        if (c->type == RW_UDIF_CHUNK_ZERO || c->type == RW_UDIF_CHUNK_IGNORE) {
            continue;
        }
        uint64_t out_off = c->rel_sector * RW_UDIF_SECTOR;
        uint64_t out_len = c->sector_cnt * RW_UDIF_SECTOR;
        if (out_len > RW_UDIF_MAX_CHUNK_OUT) {
            free(buf);
            close(out_fd);
            unlink(out_path);
            return -EFBIG;
        }
        if ((size_t)out_len > buf_cap) {
            uint8_t *nb = (uint8_t *)realloc(buf, (size_t)out_len);
            if (nb == NULL) {
                free(buf);
                close(out_fd);
                unlink(out_path);
                return -ENOMEM;
            }
            buf = nb;
            buf_cap = (size_t)out_len;
        }
        size_t got = 0;
        int rc = rw_udif_decompress_chunk(in_fd, c, buf, (size_t)out_len, &got);
        if (rc != 0) {
            free(buf);
            close(out_fd);
            unlink(out_path);
            return rc;
        }
        size_t wlen = (got < (size_t)out_len) ? got : (size_t)out_len;
        rc = rw_udif_pwrite_all(out_fd, out_off, buf, wlen);
        if (rc != 0) {
            free(buf);
            close(out_fd);
            unlink(out_path);
            return rc;
        }
    }
    free(buf);
    if (close(out_fd) != 0) {
        int e = -errno;
        unlink(out_path);
        return e;
    }
    return 0;
}

static inline int rw_udif_find_gpt_apfs(int fd, uint64_t file_size, uint64_t *out_off, uint64_t *out_len) {
    if (file_size < 34u * RW_UDIF_SECTOR) {
        return 0;
    }
    uint8_t hdr[92];
    if (rw_udif_pread_all(fd, RW_UDIF_SECTOR, hdr, sizeof(hdr)) != 0) {
        return 0;
    }
    if (memcmp(hdr, "EFI PART", 8) != 0) {
        return 0;
    }
    uint64_t ent_lba = rw_udif_le64(hdr + 72);
    uint32_t ent_cnt = rw_udif_le32(hdr + 80);
    uint32_t ent_sz = rw_udif_le32(hdr + 84);
    if (ent_sz < 128u || ent_sz > 512u || ent_cnt == 0 || ent_cnt > 128u) {
        return 0;
    }
    for (uint32_t i = 0; i < ent_cnt; i++) {
        uint8_t ent[128];
        uint64_t eoff = ent_lba * RW_UDIF_SECTOR + (uint64_t)i * (uint64_t)ent_sz;
        if (eoff + 128u > file_size) break;
        if (rw_udif_pread_all(fd, eoff, ent, sizeof(ent)) != 0) break;
        uint64_t flba = rw_udif_le64(ent + 32);
        uint64_t llba = rw_udif_le64(ent + 40);
        if (flba == 0 || llba < flba) continue;
        uint64_t poff = flba * RW_UDIF_SECTOR;
        uint64_t plen = (llba - flba + 1u) * RW_UDIF_SECTOR;
        if (poff + 36u > file_size || plen < 4096u || poff + plen > file_size) continue;
        uint8_t magic[4];
        if (rw_udif_pread_all(fd, poff + 32u, magic, 4u) == 0 && memcmp(magic, "NXSB", 4) == 0) {
            *out_off = poff;
            *out_len = plen;
            return 1;
        }
    }
    return 0;
}

static inline int rw_udif_extract_apfs_from_file(const char *in_path,
                                                 const char *tmp_apfs_path,
                                                 uint64_t *out_slice_off,
                                                 uint64_t *out_slice_len) {
    *out_slice_off = 0;
    *out_slice_len = 0;

    int fd = open(in_path, O_RDONLY | O_CLOEXEC);
    if (fd < 0) {
        return -errno;
    }
    struct stat st;
    if (fstat(fd, &st) != 0 || st.st_size < 64) {
        close(fd);
        return -EINVAL;
    }
    uint64_t fsz = (uint64_t)st.st_size;

    /* Case 1: raw APFS image directly ("NXSB" at offset 32). */
    uint8_t m4[4];
    if (rw_udif_pread_all(fd, 32u, m4, 4u) == 0 && memcmp(m4, "NXSB", 4) == 0) {
        close(fd);
        *out_slice_off = 0;
        *out_slice_len = fsz;
        return RW_UDIF_ALREADY_RAW;
    }

    /* Case 2: raw GPT image containing an APFS partition. */
    uint64_t gpt_off = 0, gpt_len = 0;
    if (rw_udif_find_gpt_apfs(fd, fsz, &gpt_off, &gpt_len)) {
        close(fd);
        *out_slice_off = gpt_off;
        *out_slice_len = gpt_len;
        return RW_UDIF_ALREADY_RAW;
    }

    /* Case 3: Apple UDIF (.dmg) with trailing 512-byte "koly" header. */
    if (fsz < RW_UDIF_KOLY_SIZE) {
        close(fd);
        return -EINVAL;
    }
    uint8_t koly[RW_UDIF_KOLY_SIZE];
    int rc = rw_udif_pread_all(fd, fsz - RW_UDIF_KOLY_SIZE, koly, sizeof(koly));
    if (rc != 0) {
        close(fd);
        return rc;
    }
    if (memcmp(koly, "koly", 4) != 0) {
        close(fd);
        return -EINVAL;
    }
    uint64_t data_fork_off = rw_udif_be64(koly + 0x18);
    uint64_t xml_off = rw_udif_be64(koly + 0xD8);
    uint64_t xml_len = rw_udif_be64(koly + 0xE0);
    if (xml_len == 0 || xml_len > RW_UDIF_MAX_XML_BYTES || xml_off > fsz || xml_len > fsz - xml_off) {
        close(fd);
        return -EINVAL;
    }
    char *xml = (char *)malloc((size_t)xml_len + 1u);
    if (xml == NULL) {
        close(fd);
        return -ENOMEM;
    }
    rc = rw_udif_pread_all(fd, xml_off, xml, (size_t)xml_len);
    if (rc != 0) {
        free(xml);
        close(fd);
        return rc;
    }
    xml[xml_len] = '\0';

    const char *blkx = strstr(xml, "<key>blkx</key>");
    if (blkx == NULL) {
        free(xml);
        close(fd);
        return -ENOENT;
    }
    const char *arr_end = strstr(blkx, "</array>");
    if (arr_end == NULL) {
        arr_end = xml + xml_len;
    }

    int extracted = 0;
    const char *scan = blkx;
    struct rw_udif_mish fallback;
    memset(&fallback, 0, sizeof(fallback));

    while (scan < arr_end) {
        const char *dk = strstr(scan, "<key>Data</key>");
        if (dk == NULL || dk >= arr_end) {
            break;
        }
        const char *ds = strstr(dk, "<data>");
        if (ds == NULL || ds >= arr_end) {
            break;
        }
        ds += 6;
        const char *de = strstr(ds, "</data>");
        if (de == NULL || de > arr_end) {
            break;
        }
        scan = de + 7;

        uint8_t *blob = NULL;
        size_t blob_len = 0;
        if (rw_udif_b64_decode(ds, (size_t)(de - ds), &blob, &blob_len) != 0) {
            continue;
        }
        struct rw_udif_mish m;
        int prc = rw_udif_parse_mish(blob, blob_len, data_fork_off, &m);
        free(blob);
        if (prc != 0) {
            continue;
        }
        if (rw_udif_mish_has_apfs_magic(fd, &m)) {
            rc = rw_udif_write_mish(fd, &m, tmp_apfs_path);
            rw_udif_free_mish(&m);
            if (rc == 0) {
                extracted = 1;
                break;
            }
            rw_udif_free_mish(&fallback);
            free(xml);
            close(fd);
            return rc;
        }
        if (m.sector_count > fallback.sector_count) {
            rw_udif_free_mish(&fallback);
            fallback = m;
        } else {
            rw_udif_free_mish(&m);
        }
    }

    free(xml);
    if (!extracted && fallback.nchunks > 0) {
        rc = rw_udif_write_mish(fd, &fallback, tmp_apfs_path);
        rw_udif_free_mish(&fallback);
        close(fd);
        if (rc != 0) {
            return rc;
        }
        int tfd = open(tmp_apfs_path, O_RDONLY | O_CLOEXEC);
        if (tfd < 0) {
            return -errno;
        }
        struct stat tst;
        if (fstat(tfd, &tst) == 0 && tst.st_size >= 64) {
            uint64_t tsz = (uint64_t)tst.st_size;
            uint8_t tm[4];
            if (rw_udif_pread_all(tfd, 32u, tm, 4u) == 0 && memcmp(tm, "NXSB", 4) == 0) {
                close(tfd);
                *out_slice_off = 0;
                *out_slice_len = tsz;
                return 0;
            }
            if (rw_udif_find_gpt_apfs(tfd, tsz, &gpt_off, &gpt_len)) {
                close(tfd);
                *out_slice_off = gpt_off;
                *out_slice_len = gpt_len;
                return 0;
            }
        }
        close(tfd);
        unlink(tmp_apfs_path);
        return -EIO;
    }

    rw_udif_free_mish(&fallback);
    close(fd);
    if (!extracted) {
        return -ENOENT;
    }
    struct stat tst;
    if (stat(tmp_apfs_path, &tst) == 0) {
        *out_slice_len = (uint64_t)tst.st_size;
    }
    return 0;
}

#endif /* RW_UDIF_DMG_CORE_H */
