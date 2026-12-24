#ifndef REDWOOD_PKR110_HARDENING_H
#define REDWOOD_PKR110_HARDENING_H

/*
 * Candidate pure-integer kernel hardening helpers for NX789J (SM8750 / w20 candidate).
 * - Zero floating-point types or operations (FP_ARITH=0, 0 ___udivti3).
 * - Zero kernel-only header dependencies so it compiles under host ASan+UBSan -Werror.
 */
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>

/* ---- 1. QRTR 256-slot server table & active QRTR_NEW_LOOKUP builder ---- */

#define RW_QRTR_MAX_SERVERS       256u
#define RW_QRTR_PKT_NEW_LOOKUP    10u
#define RW_QMI_SVC_DMS            2u

typedef struct {
    uint32_t service;
    uint32_t instance;
    uint32_t node;
    uint32_t port;
    bool there;
} rw_qrtr_server_entry_t;

typedef struct {
    rw_qrtr_server_entry_t entries[RW_QRTR_MAX_SERVERS];
    uint32_t active_count;
    uint32_t table_full_drops;
} rw_qrtr_server_table_t;

static inline void rw_qrtr_table_init(rw_qrtr_server_table_t *tbl) {
    if (tbl == NULL) {
        return;
    }
    memset(tbl, 0, sizeof(*tbl));
}

static inline bool rw_qrtr_table_upsert(
    rw_qrtr_server_table_t *tbl,
    uint32_t service, uint32_t instance, uint32_t node, uint32_t port) {
    int32_t free_idx = -1;
    if (tbl == NULL) {
        return false;
    }
    for (uint32_t i = 0u; i < RW_QRTR_MAX_SERVERS; i++) {
        rw_qrtr_server_entry_t *e = &tbl->entries[i];
        if (e->there && e->node == node && e->port == port) {
            e->service = service;
            e->instance = instance;
            return true;
        }
        if (!e->there && free_idx < 0) {
            free_idx = (int32_t)i;
        }
    }
    if (free_idx < 0) {
        tbl->table_full_drops++;
        return false;
    }
    tbl->entries[free_idx].service = service;
    tbl->entries[free_idx].instance = instance;
    tbl->entries[free_idx].node = node;
    tbl->entries[free_idx].port = port;
    tbl->entries[free_idx].there = true;
    tbl->active_count++;
    return true;
}

static inline bool rw_qrtr_table_remove(
    rw_qrtr_server_table_t *tbl, uint32_t node, uint32_t port) {
    if (tbl == NULL) {
        return false;
    }
    for (uint32_t i = 0u; i < RW_QRTR_MAX_SERVERS; i++) {
        rw_qrtr_server_entry_t *e = &tbl->entries[i];
        if (e->there && e->node == node && e->port == port) {
            e->there = false;
            if (tbl->active_count > 0u) {
                tbl->active_count--;
            }
            return true;
        }
    }
    return false;
}

static inline bool rw_qrtr_table_find(
    const rw_qrtr_server_table_t *tbl,
    uint32_t service, uint32_t *node_out, uint32_t *port_out) {
    if (tbl == NULL) {
        return false;
    }
    for (uint32_t i = 0u; i < RW_QRTR_MAX_SERVERS; i++) {
        const rw_qrtr_server_entry_t *e = &tbl->entries[i];
        if (e->there && e->service == service) {
            if (node_out != NULL) {
                *node_out = e->node;
            }
            if (port_out != NULL) {
                *port_out = e->port;
            }
            return true;
        }
    }
    return false;
}

static inline void rw_qrtr_wr_le32(uint8_t *p, uint32_t v) {
    p[0] = (uint8_t)(v & 0xffu);
    p[1] = (uint8_t)((v >> 8) & 0xffu);
    p[2] = (uint8_t)((v >> 16) & 0xffu);
    p[3] = (uint8_t)((v >> 24) & 0xffu);
}

/* Builds the exact 20-byte QRTR_NEW_LOOKUP control payload. */
static inline size_t rw_qrtr_build_new_lookup_pkt(
    uint8_t out[20], uint32_t service, uint32_t instance) {
    if (out == NULL) {
        return 0u;
    }
    rw_qrtr_wr_le32(out + 0u, RW_QRTR_PKT_NEW_LOOKUP);
    rw_qrtr_wr_le32(out + 4u, service);
    rw_qrtr_wr_le32(out + 8u, instance);
    rw_qrtr_wr_le32(out + 12u, 0u);
    rw_qrtr_wr_le32(out + 16u, 0u);
    return 20u;
}

/* ---- 2. IEEE 802.11ac/ax/be 5 GHz 20/40/80/160 MHz channel-width resolver ---- */

typedef enum {
    RW_WIFI_BW_20 = 20,
    RW_WIFI_BW_40 = 40,
    RW_WIFI_BW_80 = 80,
    RW_WIFI_BW_160 = 160
} rw_wifi_chan_width_t;

static inline uint32_t rw_wifi_freq_of_5g_index(uint8_t idx) {
    if (idx == 0u || idx > 200u) {
        return 0u;
    }
    return 5000u + (uint32_t)idx * 5u;
}

static inline int32_t rw_wifi_abs_i32(int32_t v) {
    return v < 0 ? -v : v;
}

static inline bool rw_wifi_valid_center_delta_160(int32_t delta) {
    int32_t a = rw_wifi_abs_i32(delta);
    return a == 10 || a == 30 || a == 50 || a == 70;
}

static inline bool rw_wifi_valid_center_delta_80(int32_t delta) {
    int32_t a = rw_wifi_abs_i32(delta);
    return a == 10 || a == 30;
}

/*
 * Resolves 5 GHz STA channel width and center_freq1 from HT + VHT Operation IEs.
 * - Strictly enforces max_bw_mhz >= 160 before returning RW_WIFI_BW_160.
 * - Recognizes both legacy VHT (width==2) and modern Wi-Fi 6/7 (width==1 && |ccfs1-ccfs0|==8).
 * - vht_op_ie points to the full IE (tag, len, width, ccfs0, ccfs1, ...; len >= 5 => total >= 7).
 */
static inline rw_wifi_chan_width_t rw_wifi_resolve_5g_chan_width(
    uint32_t primary_mhz,
    int max_bw_mhz,
    bool ht_any40,
    uint8_t ht_offset,
    const uint8_t *vht_op_ie,
    size_t vht_op_len,
    uint32_t *out_center_freq1) {
    uint32_t center = primary_mhz;
    if (out_center_freq1 != NULL) {
        *out_center_freq1 = primary_mhz;
    }
    if (primary_mhz >= 4900u && max_bw_mhz >= 80 &&
        vht_op_ie != NULL && vht_op_len >= 7u && vht_op_ie[1] >= 5u) {
        uint8_t vht_w = vht_op_ie[2];
        uint8_t ccfs0 = vht_op_ie[3];
        uint8_t ccfs1 = vht_op_ie[4];
        uint32_t f0 = rw_wifi_freq_of_5g_index(ccfs0);
        uint32_t f1 = (ccfs1 > 0u && ccfs1 < 200u) ? rw_wifi_freq_of_5g_index(ccfs1) : 0u;
        int32_t diff_idx = rw_wifi_abs_i32((int32_t)ccfs1 - (int32_t)ccfs0);

        /* Modern Wi-Fi 6/7 160 MHz: width=1, |ccfs1 - ccfs0| = 8 (40 MHz apart). */
        if (vht_w == 1u && ccfs1 > 0u && diff_idx == 8 && f1 != 0u) {
            if (max_bw_mhz >= 160 && rw_wifi_valid_center_delta_160((int32_t)f1 - (int32_t)primary_mhz)) {
                center = f1;
                if (out_center_freq1 != NULL) {
                    *out_center_freq1 = center;
                }
                return RW_WIFI_BW_160;
            }
            /* Clamp cleanly to 80 MHz half-segment when max_bw_mhz < 160. */
            if (f0 != 0u && rw_wifi_valid_center_delta_80((int32_t)f0 - (int32_t)primary_mhz)) {
                center = f0;
                if (out_center_freq1 != NULL) {
                    *out_center_freq1 = center;
                }
                return RW_WIFI_BW_80;
            }
        }

        /* Legacy VHT 160 MHz: width=2.
         * Standard 802.11ac puts 160 MHz center in ccfs0 (ccfs1=0); some APs place
         * primary 80 MHz in ccfs0 and secondary 80 MHz in ccfs1 (|f1 - f0| == 80 MHz). */
        if (vht_w == 2u && f0 != 0u) {
            uint32_t c160 = f0;
            if (f1 != 0u && rw_wifi_abs_i32((int32_t)f1 - (int32_t)f0) == 80) {
                c160 = (f0 + f1) / 2u;
            }
            if (max_bw_mhz >= 160 && rw_wifi_valid_center_delta_160((int32_t)c160 - (int32_t)primary_mhz)) {
                center = c160;
                if (out_center_freq1 != NULL) {
                    *out_center_freq1 = center;
                }
                return RW_WIFI_BW_160;
            }
            /* Clamp cleanly down to 80 MHz when max_bw_mhz < 160. */
            uint32_t c80 = (primary_mhz < c160) ? (c160 - 40u) : (c160 + 40u);
            if (rw_wifi_valid_center_delta_80((int32_t)c80 - (int32_t)primary_mhz)) {
                center = c80;
                if (out_center_freq1 != NULL) {
                    *out_center_freq1 = center;
                }
                return RW_WIFI_BW_80;
            }
        }

        /* Standard VHT 80 MHz: width=1. */
        if (vht_w == 1u && f0 != 0u && rw_wifi_valid_center_delta_80((int32_t)f0 - (int32_t)primary_mhz)) {
            center = f0;
            if (out_center_freq1 != NULL) {
                *out_center_freq1 = center;
            }
            return RW_WIFI_BW_80;
        }
    }

    if (ht_any40 && max_bw_mhz >= 40 && (ht_offset == 1u || ht_offset == 3u)) {
        center = (ht_offset == 1u) ? (primary_mhz + 10u) : (primary_mhz - 10u);
        if (out_center_freq1 != NULL) {
            *out_center_freq1 = center;
        }
        return RW_WIFI_BW_40;
    }
    return RW_WIFI_BW_20;
}

#endif /* REDWOOD_PKR110_HARDENING_H */
