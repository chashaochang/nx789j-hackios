/*
 * rw_display_align_core.h -- Pure-C display corner, snapshot aspect-fill,
 * and MobileGestalt CacheData verification/patching helpers for NX789J.
 *
 * Designed for host dual-compiler ASan+UBSan testing and zero-dependency
 * inclusion by both RedwoodDisplayAlign.m and rw_patch_mg_screenclass.c.
 */
#ifndef RW_DISPLAY_ALIGN_CORE_H
#define RW_DISPLAY_ALIGN_CORE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#define RW_DA_DEFAULT_CORNER_RADIUS     14.0
#define RW_DA_DEFAULT_THRESHOLD         20.0
#define RW_DA_MAX_CORNER_RADIUS         62.0
#define RW_DA_MAX_DISPLAY_CORNER_RADIUS 64.0

#define RW_DA_MG_ORIG_CLASS         (-1)
#define RW_DA_MG_TARGET_CLASS       36

#define RW_DA_MG_SLOT1_CANON_OFF    0x0470u
#define RW_DA_MG_SLOT2_CANON_OFF    0x15e0u

typedef struct {
    double topLeft;
    double bottomLeft;
    double bottomRight;
    double topRight;
} rw_da_corner_radii_t;

static inline bool
rw_da_is_finite(double v)
{
    return (v == v) && ((v - v) == 0.0);
}

static inline double
rw_da_parse_corner_radius_env(const char *env_val, bool *override_enabled)
{
    char *endp = NULL;
    double v;

    if (override_enabled != NULL) {
        *override_enabled = true;
    }
    if (env_val == NULL || env_val[0] == '\0') {
        return RW_DA_DEFAULT_CORNER_RADIUS;
    }
    if (strcmp(env_val, "native") == 0 ||
        strcmp(env_val, "off") == 0 ||
        strcmp(env_val, "-1") == 0) {
        if (override_enabled != NULL) {
            *override_enabled = false;
        }
        return RW_DA_MAX_CORNER_RADIUS;
    }
    v = strtod(env_val, &endp);
    if (endp == env_val || (endp != NULL && *endp != '\0') ||
        !rw_da_is_finite(v) || v < 0.0 || v > RW_DA_MAX_CORNER_RADIUS) {
        return RW_DA_DEFAULT_CORNER_RADIUS;
    }
    return v;
}

static inline bool
rw_da_is_ascii_space(char c)
{
    return c == ' ' || c == '\t' || c == '\r' || c == '\n';
}

static inline bool
rw_da_parse_corner_radius_token(
    const char *tok,
    double *out_radius,
    bool *out_override_enabled)
{
    char *endp = NULL;
    double v;

    if (tok == NULL || tok[0] == '\0') {
        return false;
    }
    if (strcmp(tok, "native") == 0 ||
        strcmp(tok, "off") == 0 ||
        strcmp(tok, "-1") == 0) {
        if (out_override_enabled != NULL) {
            *out_override_enabled = false;
        }
        if (out_radius != NULL) {
            *out_radius = RW_DA_MAX_CORNER_RADIUS;
        }
        return true;
    }
    v = strtod(tok, &endp);
    if (endp == tok || (endp != NULL && *endp != '\0') ||
        !rw_da_is_finite(v) || v < 0.0 || v > RW_DA_MAX_CORNER_RADIUS) {
        return false;
    }
    if (out_override_enabled != NULL) {
        *out_override_enabled = true;
    }
    if (out_radius != NULL) {
        *out_radius = v;
    }
    return true;
}

static inline bool
rw_da_parse_corner_radius_conf_buf(
    const char *buf,
    size_t len,
    double *out_radius,
    bool *out_override_enabled)
{
    bool found = false;
    double best_r = RW_DA_DEFAULT_CORNER_RADIUS;
    bool best_en = true;
    size_t pos = 0u;

    if (buf == NULL || len == 0u) {
        return false;
    }

    while (pos < len) {
        size_t nl = pos;
        while (nl < len && buf[nl] != '\n') {
            nl++;
        }
        size_t ls = pos;
        size_t le = nl;
        pos = (nl < len) ? (nl + 1u) : len;

        for (size_t i = ls; i < le; i++) {
            if (buf[i] == '#') {
                le = i;
                break;
            }
        }
        while (ls < le && rw_da_is_ascii_space(buf[ls])) {
            ls++;
        }
        while (le > ls && rw_da_is_ascii_space(buf[le - 1u])) {
            le--;
        }
        if (ls == le) {
            continue;
        }

        size_t eq = le;
        for (size_t i = ls; i < le; i++) {
            if (buf[i] == '=') {
                eq = i;
                break;
            }
        }

        size_t vs = ls;
        size_t ve = le;
        if (eq < le) {
            size_t ks = ls;
            size_t ke = eq;
            while (ks < ke && rw_da_is_ascii_space(buf[ks])) {
                ks++;
            }
            while (ke > ks && rw_da_is_ascii_space(buf[ke - 1u])) {
                ke--;
            }
            size_t klen = ke - ks;
            bool key_ok =
                (klen == 13u && memcmp(buf + ks, "corner_radius", 13u) == 0) ||
                (klen == 24u && memcmp(buf + ks, "RW_DISPLAY_CORNER_RADIUS", 24u) == 0);
            if (!key_ok) {
                continue;
            }
            vs = eq + 1u;
            ve = le;
            while (vs < ve && rw_da_is_ascii_space(buf[vs])) {
                vs++;
            }
            while (ve > vs && rw_da_is_ascii_space(buf[ve - 1u])) {
                ve--;
            }
        }

        size_t vlen = ve - vs;
        char tok[64];
        if (vlen == 0u || vlen >= sizeof(tok)) {
            continue;
        }
        memcpy(tok, buf + vs, vlen);
        tok[vlen] = '\0';

        double r = 0.0;
        bool en = true;
        if (rw_da_parse_corner_radius_token(tok, &r, &en)) {
            best_r = r;
            best_en = en;
            found = true;
        }
    }

    if (!found) {
        return false;
    }
    if (out_radius != NULL) {
        *out_radius = best_r;
    }
    if (out_override_enabled != NULL) {
        *out_override_enabled = best_en;
    }
    return true;
}

static inline double
rw_da_clamp_radius(double r, double target_pt, double threshold_pt)
{
    if (!rw_da_is_finite(r) || !rw_da_is_finite(target_pt) || !rw_da_is_finite(threshold_pt)) {
        return r;
    }
    if (target_pt < 0.0) {
        return r;
    }
    if (r >= threshold_pt && r <= RW_DA_MAX_DISPLAY_CORNER_RADIUS && target_pt < r) {
        return target_pt;
    }
    return r;
}

static inline bool
rw_da_any_radius_exceeds(double tl, double bl, double br, double tr, double limit_pt)
{
    const double vals[4] = { tl, bl, br, tr };

    if (!rw_da_is_finite(limit_pt)) {
        return false;
    }
    for (size_t i = 0u; i < 4u; i++) {
        if (rw_da_is_finite(vals[i]) && vals[i] > limit_pt) {
            return true;
        }
    }
    return false;
}

static inline bool
rw_da_is_icon_zoom_modifier_class(const char *cname)
{
    static const char *const k_substrings[] = {
        "IconZoom",
        "ZoomDown",
        "ZoomUp",
        "ToHome",
        "FromHome",
        "CenterZoom",
        "Crossblur",
        "Dosido",
        "Pulse",
        "Portal",
        "Folder",
        "Spotlight",
        "Widget",
    };

    if (cname == NULL) {
        return false;
    }
    for (size_t i = 0u; i < sizeof(k_substrings) / sizeof(k_substrings[0]); i++) {
        if (strstr(cname, k_substrings[i]) != NULL) {
            return true;
        }
    }
    return false;
}

static inline bool
rw_da_clamp_radii(
    double *tl,
    double *bl,
    double *br,
    double *tr,
    double target_pt,
    double threshold_pt)
{
    bool changed = false;
    double *ptrs[4] = { tl, bl, br, tr };

    for (size_t i = 0u; i < 4u; i++) {
        if (ptrs[i] != NULL) {
            double orig = *ptrs[i];
            double clamped = rw_da_clamp_radius(orig, target_pt, threshold_pt);
            if (clamped != orig) {
                *ptrs[i] = clamped;
                changed = true;
            }
        }
    }
    return changed;
}

/*
 * Decide whether a snapshot frame in SBAppSwitcherReusableSnapshotView should
 * expand to fill card bounds (`self.bounds`) to remove minor top/bottom black bars.
 *
 * Returns true ONLY when:
 *   - All coordinates/dimensions are finite and bounds/frame are valid (> 1.0 pt)
 *   - Same orientation (both portrait or both landscape)
 *   - Minor letterbox: (0.80 <= fh/bh < 0.995 with fw >= bw * 0.90)
 *                      OR (fy > 0.5 with fw >= bw * 0.95 and 0.80 <= fh/bh <= 1.005)
 *
 * Rejects landscape-in-portrait, portrait-in-landscape, 16:9 horizontal bars,
 * extreme ratios (< 0.80), PIPs, already full-bleed frames, and invalid dims.
 */
static inline bool
rw_da_should_fill_snapshot_frame(
    double fx,
    double fy,
    double fw,
    double fh,
    double bw,
    double bh)
{
    if (!rw_da_is_finite(fx) || !rw_da_is_finite(fy) ||
        !rw_da_is_finite(fw) || !rw_da_is_finite(fh) ||
        !rw_da_is_finite(bw) || !rw_da_is_finite(bh)) {
        return false;
    }
    if (bw <= 1.0 || bh <= 1.0 || fw <= 1.0 || fh <= 1.0) {
        return false;
    }
    if (fx < -1.0 || fy < -1.0 || fw > bw * 1.05 || fh > bh * 1.05) {
        return false;
    }

    bool b_port = (bh > bw);
    bool b_land = (bw > bh);
    bool f_port = (fh > fw);
    bool f_land = (fw > fh);
    if (!((b_port && f_port) || (b_land && f_land))) {
        return false;
    }

    double h_ratio = fh / bh;
    double w_ratio = fw / bw;

    if (h_ratio >= 0.80 && h_ratio < 0.995 && w_ratio >= 0.90) {
        return true;
    }
    if (fy > 0.5 && fw >= bw * 0.95 && h_ratio >= 0.80 && h_ratio <= 1.005) {
        return true;
    }
    return false;
}

static inline bool
rw_da_should_aspect_fill_image(
    double img_w,
    double img_h,
    double view_w,
    double view_h)
{
    if (!rw_da_is_finite(img_w) || !rw_da_is_finite(img_h) ||
        !rw_da_is_finite(view_w) || !rw_da_is_finite(view_h)) {
        return false;
    }
    if (img_w <= 1.0 || img_h <= 1.0 || view_w <= 1.0 || view_h <= 1.0) {
        return false;
    }
    bool i_port = (img_h > img_w);
    bool i_land = (img_w > img_h);
    bool v_port = (view_h > view_w);
    bool v_land = (view_w > view_h);
    if (!((i_port && v_port) || (i_land && v_land))) {
        return false;
    }
    double img_ar = img_w / img_h;
    double view_ar = view_w / view_h;
    double ratio = img_ar / view_ar;
    return (ratio >= 0.80 && ratio <= 1.25);
}

static inline uint32_t
rw_da_read_u32_le(const uint8_t *p)
{
    return (uint32_t)p[0] |
           ((uint32_t)p[1] << 8) |
           ((uint32_t)p[2] << 16) |
           ((uint32_t)p[3] << 24);
}

static inline void
rw_da_write_u32_le(uint8_t *p, uint32_t v)
{
    p[0] = (uint8_t)(v & 0xffu);
    p[1] = (uint8_t)((v >> 8) & 0xffu);
    p[2] = (uint8_t)((v >> 16) & 0xffu);
    p[3] = (uint8_t)((v >> 24) & 0xffu);
}

static inline bool
rw_da_bytes_all_zero(const uint8_t *p, size_t n)
{
    for (size_t i = 0u; i < n; i++) {
        if (p[i] != 0u) {
            return false;
        }
    }
    return true;
}

static inline bool
rw_da_is_one_qword(const uint8_t *p)
{
    return p[0] == 1u &&
           p[1] == 0u && p[2] == 0u && p[3] == 0u &&
           p[4] == 0u && p[5] == 0u && p[6] == 0u && p[7] == 0u;
}

/*
 * Neighborhood validator for CacheData slot 1 (~0x0470):
 *   [-0x38..-0x31]: 01 00 00 00 00 00 00 00
 *   [-0x30..-0x01]: 48 bytes of 0x00
 *   [+0x00..+0x03]: expected_u32 (0xffffffff or 0x00000024)
 *   [+0x04..+0x2f]: 44 bytes of 0x00
 *   [+0x30..+0x47]: 3 x (01 00 00 00 00 00 00 00)
 */
static inline bool
rw_da_mg_match_slot1_at(const uint8_t *buf, size_t len, size_t off, uint32_t expected_u32)
{
    if (off < 0x38u || off > len || (len - off) < 0x48u) {
        return false;
    }
    if (!rw_da_is_one_qword(buf + off - 0x38u)) {
        return false;
    }
    if (!rw_da_bytes_all_zero(buf + off - 0x30u, 0x30u)) {
        return false;
    }
    if (rw_da_read_u32_le(buf + off) != expected_u32) {
        return false;
    }
    if (!rw_da_bytes_all_zero(buf + off + 4u, 0x2cu)) {
        return false;
    }
    for (size_t k = 0u; k < 3u; k++) {
        if (!rw_da_is_one_qword(buf + off + 0x30u + k * 8u)) {
            return false;
        }
    }
    return true;
}

/*
 * Neighborhood validator for CacheData slot 2 (~0x15e0):
 *   [-0x20..-0x09]: 3 x (01 00 00 00 00 00 00 00)
 *   [-0x08..-0x01]: 8 bytes of 0x00
 *   [+0x00..+0x03]: expected_u32 (0xffffffff or 0x00000024)
 *   [+0x04..+0x07]: 4 bytes of 0x00
 *   [+0x08..+0x0f]: 8 bytes of 0x01 (start of boolean capability array)
 *   [+0x10..+0x17]: 8 bytes each <= 0x01
 */
static inline bool
rw_da_mg_match_slot2_at(const uint8_t *buf, size_t len, size_t off, uint32_t expected_u32)
{
    if (off < 0x20u || off > len || (len - off) < 0x18u) {
        return false;
    }
    for (size_t k = 0u; k < 3u; k++) {
        if (!rw_da_is_one_qword(buf + off - 0x20u + k * 8u)) {
            return false;
        }
    }
    if (!rw_da_bytes_all_zero(buf + off - 8u, 8u)) {
        return false;
    }
    if (rw_da_read_u32_le(buf + off) != expected_u32) {
        return false;
    }
    if (!rw_da_bytes_all_zero(buf + off + 4u, 4u)) {
        return false;
    }
    for (size_t i = 0u; i < 8u; i++) {
        if (buf[off + 8u + i] != 1u) {
            return false;
        }
    }
    for (size_t i = 8u; i < 16u; i++) {
        if (buf[off + 8u + i] > 1u) {
            return false;
        }
    }
    return true;
}

static inline bool
rw_da_patch_mg_cachedata_val(
    uint8_t *buf,
    size_t len,
    int32_t old_val,
    int32_t new_val,
    size_t *patched_count)
{
    const uint32_t old_u32 = (uint32_t)old_val;
    const uint32_t new_u32 = (uint32_t)new_val;
    size_t s1_old_cnt = 0u, s1_new_cnt = 0u;
    size_t s2_old_cnt = 0u, s2_new_cnt = 0u;
    size_t s1_old_off = 0u, s2_old_off = 0u;
    size_t changed = 0u;

    if (patched_count != NULL) {
        *patched_count = 0u;
    }
    if (buf == NULL || len < 0x80u || old_u32 == new_u32) {
        return false;
    }

    /* 1. Fast canonical offset check observed in 23G90 MobileGestalt.plist (6309 B) */
    if (len >= 0x1600u) {
        bool c1_old = rw_da_mg_match_slot1_at(buf, len, RW_DA_MG_SLOT1_CANON_OFF, old_u32);
        bool c1_new = rw_da_mg_match_slot1_at(buf, len, RW_DA_MG_SLOT1_CANON_OFF, new_u32);
        bool c2_old = rw_da_mg_match_slot2_at(buf, len, RW_DA_MG_SLOT2_CANON_OFF, old_u32);
        bool c2_new = rw_da_mg_match_slot2_at(buf, len, RW_DA_MG_SLOT2_CANON_OFF, new_u32);
        if ((c1_old || c1_new) && (c2_old || c2_new)) {
            if (c1_old) {
                rw_da_write_u32_le(buf + RW_DA_MG_SLOT1_CANON_OFF, new_u32);
                changed++;
            }
            if (c2_old) {
                rw_da_write_u32_le(buf + RW_DA_MG_SLOT2_CANON_OFF, new_u32);
                changed++;
            }
            if (patched_count != NULL) {
                *patched_count = changed;
            }
            return true;
        }
    }

    /* 2. Fallback safe neighborhood signature scan on 8-byte aligned offsets */
    for (size_t off = 0u; off + 4u <= len; off += 8u) {
        if (rw_da_mg_match_slot1_at(buf, len, off, old_u32)) {
            if (s1_old_cnt == 0u) {
                s1_old_off = off;
            }
            s1_old_cnt++;
        } else if (rw_da_mg_match_slot1_at(buf, len, off, new_u32)) {
            s1_new_cnt++;
        }

        if (rw_da_mg_match_slot2_at(buf, len, off, old_u32)) {
            if (s2_old_cnt == 0u) {
                s2_old_off = off;
            }
            s2_old_cnt++;
        } else if (rw_da_mg_match_slot2_at(buf, len, off, new_u32)) {
            s2_new_cnt++;
        }
    }

    size_t s1_tot = s1_old_cnt + s1_new_cnt;
    size_t s2_tot = s2_old_cnt + s2_new_cnt;
    if (s1_tot > 1u || s2_tot > 1u || (s1_tot + s2_tot) == 0u) {
        return false;
    }

    if (s1_old_cnt == 1u) {
        rw_da_write_u32_le(buf + s1_old_off, new_u32);
        changed++;
    }
    if (s2_old_cnt == 1u) {
        rw_da_write_u32_le(buf + s2_old_off, new_u32);
        changed++;
    }
    if (patched_count != NULL) {
        *patched_count = changed;
    }
    return true;
}

static inline bool
rw_da_patch_mg_cachedata(uint8_t *buf, size_t len, size_t *patched_count)
{
    return rw_da_patch_mg_cachedata_val(
        buf, len, RW_DA_MG_ORIG_CLASS, RW_DA_MG_TARGET_CLASS, patched_count);
}

static inline uint64_t
rw_da_read_be_n(const uint8_t *p, size_t n)
{
    uint64_t v = 0u;
    for (size_t i = 0u; i < n; i++) {
        v = (v << 8) | (uint64_t)p[i];
    }
    return v;
}

static inline bool
rw_da_bplist_read_len(
    const uint8_t *plist,
    size_t limit,
    size_t pos,
    uint8_t low_nibble,
    uint64_t *out_len,
    size_t *out_payload_pos)
{
    if (pos >= limit) {
        return false;
    }
    if (low_nibble != 0x0fu) {
        *out_len = (uint64_t)low_nibble;
        *out_payload_pos = pos + 1u;
        return true;
    }
    if (pos + 1u >= limit) {
        return false;
    }
    uint8_t int_marker = plist[pos + 1u];
    if ((int_marker & 0xf0u) != 0x10u) {
        return false;
    }
    uint8_t npow = int_marker & 0x0fu;
    if (npow > 3u) {
        return false;
    }
    size_t nbytes = (size_t)1u << npow;
    if (nbytes > limit - (pos + 2u)) {
        return false;
    }
    *out_len = rw_da_read_be_n(plist + pos + 2u, nbytes);
    *out_payload_pos = pos + 2u + nbytes;
    return true;
}

static inline bool
rw_da_bplist_obj_off(
    const uint8_t *plist,
    size_t off_tbl_off,
    uint8_t off_int_sz,
    uint64_t num_objects,
    uint64_t obj_idx,
    size_t *out_off)
{
    if (obj_idx >= num_objects) {
        return false;
    }
    uint64_t off = rw_da_read_be_n(plist + off_tbl_off + (size_t)obj_idx * off_int_sz, off_int_sz);
    if (off < 8u || off >= off_tbl_off) {
        return false;
    }
    *out_off = (size_t)off;
    return true;
}

/*
 * Locate the raw contiguous payload of top-level dictionary key "CacheData"
 * inside an Apple binary plist ("bplist00").
 */
static inline bool
rw_da_find_bplist_cachedata(
    const uint8_t *plist,
    size_t plist_len,
    size_t *out_off,
    size_t *out_len)
{
    if (plist == NULL || out_off == NULL || out_len == NULL) {
        return false;
    }
    *out_off = 0u;
    *out_len = 0u;
    if (plist_len < 40u || memcmp(plist, "bplist00", 8) != 0) {
        return false;
    }

    const uint8_t *tr = plist + plist_len - 32u;
    uint8_t off_int_sz = tr[6];
    uint8_t obj_ref_sz = tr[7];
    uint64_t num_objects = rw_da_read_be_n(tr + 8u, 8u);
    uint64_t top_object = rw_da_read_be_n(tr + 16u, 8u);
    uint64_t off_tbl_off_u64 = rw_da_read_be_n(tr + 24u, 8u);

    if (!(off_int_sz == 1u || off_int_sz == 2u || off_int_sz == 4u || off_int_sz == 8u)) {
        return false;
    }
    if (!(obj_ref_sz == 1u || obj_ref_sz == 2u || obj_ref_sz == 4u)) {
        return false;
    }
    if (num_objects == 0u || num_objects > 1000000u || top_object >= num_objects) {
        return false;
    }
    if (off_tbl_off_u64 < 8u || off_tbl_off_u64 >= (uint64_t)(plist_len - 32u)) {
        return false;
    }
    size_t off_tbl_off = (size_t)off_tbl_off_u64;
    uint64_t tbl_bytes = num_objects * (uint64_t)off_int_sz;
    if (tbl_bytes > (uint64_t)(plist_len - 32u - off_tbl_off)) {
        return false;
    }

    size_t top_off = 0u;
    if (!rw_da_bplist_obj_off(plist, off_tbl_off, off_int_sz, num_objects, top_object, &top_off)) {
        return false;
    }
    if ((plist[top_off] & 0xf0u) != 0xd0u) {
        return false;
    }

    uint64_t dict_cnt = 0u;
    size_t refs_pos = 0u;
    if (!rw_da_bplist_read_len(plist, off_tbl_off, top_off, plist[top_off] & 0x0fu, &dict_cnt, &refs_pos)) {
        return false;
    }
    if (dict_cnt == 0u || dict_cnt > num_objects) {
        return false;
    }
    uint64_t refs_bytes = dict_cnt * 2ULL * (uint64_t)obj_ref_sz;
    if (refs_bytes > (uint64_t)(off_tbl_off - refs_pos)) {
        return false;
    }

    for (uint64_t i = 0u; i < dict_cnt; i++) {
        uint64_t kref = rw_da_read_be_n(plist + refs_pos + (size_t)i * obj_ref_sz, obj_ref_sz);
        uint64_t vref = rw_da_read_be_n(plist + refs_pos + (size_t)(dict_cnt + i) * obj_ref_sz, obj_ref_sz);
        size_t koff = 0u, voff = 0u;
        if (!rw_da_bplist_obj_off(plist, off_tbl_off, off_int_sz, num_objects, kref, &koff)) {
            return false;
        }
        if ((plist[koff] & 0xf0u) != 0x50u) {
            continue;
        }
        uint64_t klen = 0u;
        size_t kstr_pos = 0u;
        if (!rw_da_bplist_read_len(plist, off_tbl_off, koff, plist[koff] & 0x0fu, &klen, &kstr_pos)) {
            continue;
        }
        if (klen != 9u || klen > (uint64_t)(off_tbl_off - kstr_pos)) {
            continue;
        }
        if (memcmp(plist + kstr_pos, "CacheData", 9) != 0) {
            continue;
        }

        if (!rw_da_bplist_obj_off(plist, off_tbl_off, off_int_sz, num_objects, vref, &voff)) {
            return false;
        }
        if ((plist[voff] & 0xf0u) != 0x40u) {
            return false;
        }
        uint64_t dlen = 0u;
        size_t dpos = 0u;
        if (!rw_da_bplist_read_len(plist, off_tbl_off, voff, plist[voff] & 0x0fu, &dlen, &dpos)) {
            return false;
        }
        if (dlen > (uint64_t)(off_tbl_off - dpos)) {
            return false;
        }
        *out_off = dpos;
        *out_len = (size_t)dlen;
        return true;
    }
    return false;
}

#endif /* RW_DISPLAY_ALIGN_CORE_H */
