/*
 * SPDX-License-Identifier: BSD-2-Clause-Patent
 *
 * Pure-integer Dual-SIM 5G SA + Dynamic DDS QMI builders and Dual-SIM voice
 * helpers for NX789J (SM8750 / w20 kernel candidate), adapted from
 * melvincarroz/ios-hyper drivers/board/mpss.c and nas.c.
 *
 * STRICT INVARIANTS:
 *   - Zero float/double types or operations (FP_ARITH=0, -mgeneral-regs-only clean).
 *   - Zero 128-bit division (0 ___udivti3).
 *   - Zero kernel-only headers so it compiles under host ASan+UBSan -Werror.
 */
#ifndef REDWOOD_DUALSIM_5G_CAND_H
#define REDWOOD_DUALSIM_5G_CAND_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>

#define RW_QMI_SVC_WDS                 0x01u
#define RW_QMI_SVC_NAS                 0x03u
#define RW_QMI_SVC_VOICE               0x09u
#define RW_QMI_SVC_DSD                 0x2au

#define RW_QMI_NAS_SET_SYS_SEL_PREF    0x0033u
#define RW_QMI_WDS_BIND_SUBSCRIPTION   0x00afu
#define RW_QMI_VOICE_DIAL_CALL         0x0020u
#define RW_QMI_VOICE_END_CALL          0x0021u
#define RW_QMI_VOICE_ANSWER_CALL       0x0022u
#define RW_QMI_VOICE_ALL_CALL_STAT_IND 0x002eu
#define RW_QMI_VOICE_BIND_SUBSCRIPTION 0x0044u
#define RW_QMI_DSD_SWITCH_DDS          0x0046u
#define RW_QMI_DSD_GET_CURRENT_DDS     0x0047u

#define RW_QMI_TLV_RESULT              0x02u
#define RW_QMI_TLV_NAS_NR5G_DISABLE    0x2eu
#define RW_QMI_TLV_DSD_CURRENT_DDS     0x10u

#define RW_NAS_MODE_GSM                (1u << 2)
#define RW_NAS_MODE_WCDMA              (1u << 3)
#define RW_NAS_MODE_LTE                (1u << 4)
#define RW_NAS_MODE_NR5G               (1u << 6)
#define RW_NAS_DOMAIN_CS_PS            2u

#define RW_VOICE2_ID_OFFSET            64u

static inline uint16_t
rw_qmi_rd_le16(const uint8_t *p)
{
	return (uint16_t)((uint16_t)p[0] | ((uint16_t)p[1] << 8));
}

static inline uint32_t
rw_qmi_rd_le32(const uint8_t *p)
{
	return (uint32_t)p[0] |
	    ((uint32_t)p[1] << 8) |
	    ((uint32_t)p[2] << 16) |
	    ((uint32_t)p[3] << 24);
}

static inline void
rw_qmi_put_le16(uint8_t *p, uint16_t v)
{
	p[0] = (uint8_t)(v & 0xffu);
	p[1] = (uint8_t)((v >> 8) & 0xffu);
}

static inline void
rw_qmi_put_le32(uint8_t *p, uint32_t v)
{
	p[0] = (uint8_t)(v & 0xffu);
	p[1] = (uint8_t)((v >> 8) & 0xffu);
	p[2] = (uint8_t)((v >> 16) & 0xffu);
	p[3] = (uint8_t)((v >> 24) & 0xffu);
}

static inline uint32_t
rw_qmi_write_hdr(uint8_t *out, uint16_t txn, uint16_t msg_id, uint16_t tlv_len)
{
	out[0] = 0x00u; /* request */
	rw_qmi_put_le16(out + 1, txn);
	rw_qmi_put_le16(out + 3, msg_id);
	rw_qmi_put_le16(out + 5, tlv_len);
	return 7u;
}

static inline bool
rw_dualsim_sim_allows_5g_sa(
    uint8_t sim_slot_1based,
    uint8_t active_dds_1based,
    bool dual_5g_sa_bootarg)
{
	if (sim_slot_1based != 1u && sim_slot_1based != 2u) {
		return false;
	}
	if (dual_5g_sa_bootarg) {
		return true;
	}
	return sim_slot_1based == active_dds_1based;
}

/*
 * QMI_NAS_SET_SYSTEM_SELECTION_PREF (0x0033):
 *   TLV 0x01 (1 B): emergency_mode = 0
 *   TLV 0x11 (2 B): mode_pref (LTE|WCDMA|GSM, plus NR5G if allow_5g)
 *   TLV 0x14 (1 B): change_duration = 1 (permanent)
 *   TLV 0x1c (4 B): service_domain_pref = 2 (CS+PS)
 *   TLV 0x2e (1 B): nr5g_disable_mode (0 = SA+NSA enabled, 1 = SA disabled)
 * Total: 7 + 24 = 31 bytes.
 */
static inline uint32_t
rw_qmi_nas_build_set_5g_pref(
    uint16_t txn,
    bool allow_5g,
    bool allow_5g_sa,
    uint8_t out[48])
{
	uint16_t mode = (uint16_t)(RW_NAS_MODE_GSM | RW_NAS_MODE_WCDMA | RW_NAS_MODE_LTE);
	uint32_t pos = 0u;

	if (out == NULL) {
		return 0u;
	}
	if (allow_5g) {
		mode |= RW_NAS_MODE_NR5G;
	} else {
		allow_5g_sa = false;
	}
	pos = rw_qmi_write_hdr(out, txn, RW_QMI_NAS_SET_SYS_SEL_PREF, 24u);
	/* TLV 0x01: emergency_mode */
	out[pos++] = 0x01u;
	rw_qmi_put_le16(out + pos, 1u);
	pos += 2u;
	out[pos++] = 0x00u;
	/* TLV 0x11: mode_pref */
	out[pos++] = 0x11u;
	rw_qmi_put_le16(out + pos, 2u);
	pos += 2u;
	rw_qmi_put_le16(out + pos, mode);
	pos += 2u;
	/* TLV 0x14: change_duration */
	out[pos++] = 0x14u;
	rw_qmi_put_le16(out + pos, 1u);
	pos += 2u;
	out[pos++] = 0x01u;
	/* TLV 0x1c: service_domain_pref = CS+PS (2) */
	out[pos++] = 0x1cu;
	rw_qmi_put_le16(out + pos, 4u);
	pos += 2u;
	rw_qmi_put_le32(out + pos, RW_NAS_DOMAIN_CS_PS);
	pos += 4u;
	/* TLV 0x2e: nr5g_disable_mode */
	out[pos++] = 0x2eu;
	rw_qmi_put_le16(out + pos, 1u);
	pos += 2u;
	out[pos++] = allow_5g_sa ? 0x00u : 0x01u;
	return pos;
}

static inline uint32_t
rw_qmi_dsd_build_get_current_dds(uint16_t txn, uint8_t out[16])
{
	if (out == NULL) {
		return 0u;
	}
	return rw_qmi_write_hdr(out, txn, RW_QMI_DSD_GET_CURRENT_DDS, 0u);
}

static inline uint32_t
rw_qmi_dsd_build_switch_dds(uint16_t txn, uint8_t sub_1based, uint8_t out[24])
{
	uint32_t pos;

	if (out == NULL || (sub_1based != 1u && sub_1based != 2u)) {
		return 0u;
	}
	pos = rw_qmi_write_hdr(out, txn, RW_QMI_DSD_SWITCH_DDS, 7u);
	out[pos++] = 0x01u;
	rw_qmi_put_le16(out + pos, 4u);
	pos += 2u;
	rw_qmi_put_le32(out + pos, (uint32_t)sub_1based);
	pos += 4u;
	return pos;
}

static inline uint32_t
rw_qmi_wds_build_bind_subscription(uint16_t txn, uint32_t sub_1based, uint8_t out[24])
{
	uint32_t pos;

	if (out == NULL || (sub_1based != 1u && sub_1based != 2u)) {
		return 0u;
	}
	pos = rw_qmi_write_hdr(out, txn, RW_QMI_WDS_BIND_SUBSCRIPTION, 7u);
	out[pos++] = 0x01u;
	rw_qmi_put_le16(out + pos, 4u);
	pos += 2u;
	rw_qmi_put_le32(out + pos, sub_1based);
	pos += 4u;
	return pos;
}

static inline uint32_t
rw_qmi_voice_build_bind_subscription(uint16_t txn, uint8_t sub_0based, uint8_t out[16])
{
	uint32_t pos;

	if (out == NULL || sub_0based > 1u) {
		return 0u;
	}
	pos = rw_qmi_write_hdr(out, txn, RW_QMI_VOICE_BIND_SUBSCRIPTION, 4u);
	out[pos++] = 0x01u;
	rw_qmi_put_le16(out + pos, 1u);
	pos += 2u;
	out[pos++] = sub_0based;
	return pos;
}

static inline uint8_t
rw_voice_map_call_id(uint8_t raw_id, bool is_sim2)
{
	if (raw_id == 0u) {
		return 0u;
	}
	if (is_sim2) {
		uint32_t mapped = (uint32_t)raw_id + RW_VOICE2_ID_OFFSET;
		return (mapped <= 255u) ? (uint8_t)mapped : 0u;
	}
	return (raw_id <= RW_VOICE2_ID_OFFSET) ? raw_id : 0u;
}

static inline uint8_t
rw_voice_unmap_call_id(uint8_t mapped_id, bool *out_is_sim2)
{
	if (out_is_sim2 != NULL) {
		*out_is_sim2 = false;
	}
	if (mapped_id == 0u) {
		return 0u;
	}
	if (mapped_id > RW_VOICE2_ID_OFFSET) {
		if (out_is_sim2 != NULL) {
			*out_is_sim2 = true;
		}
		return (uint8_t)(mapped_id - RW_VOICE2_ID_OFFSET);
	}
	return mapped_id;
}

static inline bool
rw_adsp_voice_dual_active(bool sim0_active, bool sim1_active)
{
	return sim0_active || sim1_active;
}

static inline bool
rw_qmi_tlv_stream_find(
    const uint8_t *tlvs,
    uint32_t tlv_len,
    uint8_t target_t,
    const uint8_t **val_out,
    uint16_t *len_out)
{
	uint32_t pos = 0u;

	if (tlvs == NULL || val_out == NULL || len_out == NULL) {
		return false;
	}
	while (pos + 3u <= tlv_len) {
		uint8_t t = tlvs[pos];
		uint16_t l = rw_qmi_rd_le16(tlvs + pos + 1u);
		if (l > tlv_len - (pos + 3u)) {
			return false;
		}
		if (t == target_t) {
			*val_out = tlvs + pos + 3u;
			*len_out = l;
			return true;
		}
		pos += 3u + (uint32_t)l;
	}
	return false;
}

static inline bool
rw_qmi_resp_result_ok(const uint8_t *tlvs, uint32_t tlv_len)
{
	const uint8_t *rv = NULL;
	uint16_t rl = 0u;

	if (!rw_qmi_tlv_stream_find(tlvs, tlv_len, RW_QMI_TLV_RESULT, &rv, &rl) || rl < 4u) {
		return false;
	}
	return rw_qmi_rd_le16(rv) == 0u;
}

static inline bool
rw_qmi_parse_sub_u32_or_u8(const uint8_t *v, uint16_t vl, uint32_t *out)
{
	if (v == NULL || out == NULL) {
		return false;
	}
	if (vl == 4u) {
		*out = rw_qmi_rd_le32(v);
		return true;
	}
	if (vl == 1u) {
		*out = (uint32_t)v[0];
		return true;
	}
	return false;
}

/*
 * Clamp existing QMI_NAS_SET_SYSTEM_SELECTION_PREF (0x0033) TLV 0x2e
 * (nr5g_disable_mode, 1 B) from 0x00 (SA+NSA enabled) to 0x01 (SA disabled)
 * strictly for non-DDS slots when dual_5g_sa is disabled.
 * Never appends speculative TLVs when TLV 0x2e is absent and never clobbers
 * 0x02 (NSA disabled) or explicit user LTE-only preferences.
 */
static inline bool
rw_qmi_nas_clamp_0033_nr5g_sa(
    uint8_t *tlvs,
    uint32_t tlv_len,
    uint8_t sim_slot_1based,
    uint8_t active_dds_1based,
    bool dual_5g_sa_bootarg)
{
	uint32_t pos = 0u;

	if (tlvs == NULL || tlv_len < 3u) {
		return false;
	}
	if (rw_dualsim_sim_allows_5g_sa(sim_slot_1based, active_dds_1based, dual_5g_sa_bootarg)) {
		return false;
	}
	while (pos + 3u <= tlv_len) {
		uint8_t t = tlvs[pos];
		uint16_t l = rw_qmi_rd_le16(tlvs + pos + 1u);
		if (l > tlv_len - (pos + 3u)) {
			return false;
		}
		if (t == RW_QMI_TLV_NAS_NR5G_DISABLE && l == 1u) {
			if (tlvs[pos + 3u] == 0x00u) {
				tlvs[pos + 3u] = 0x01u;
				return true;
			}
			return false;
		}
		pos += 3u + (uint32_t)l;
	}
	return false;
}

/*
 * Remap a 1-byte QMI_VOICE call_id TLV in-place for SIM 2 (RW_VOICE2_ID_OFFSET=64).
 * Only for fixed 1-byte TLVs (0x0021/0x0022 TLV 0x01, 0x0020 RESP TLV 0x10).
 * Variable-stride 0x002e ALL_CALL_STATUS_IND is intentionally NOT mutated here
 * without a verified SM8750 2-SIM capture.
 */
static inline bool
rw_qmi_voice_remap_call_id_tlv(
    uint8_t *tlvs,
    uint32_t tlv_len,
    uint8_t target_t,
    bool is_sim2,
    bool to_modem)
{
	uint32_t pos = 0u;

	if (tlvs == NULL || tlv_len < 3u || !is_sim2) {
		return false;
	}
	while (pos + 3u <= tlv_len) {
		uint8_t t = tlvs[pos];
		uint16_t l = rw_qmi_rd_le16(tlvs + pos + 1u);
		if (l > tlv_len - (pos + 3u)) {
			return false;
		}
		if (t == target_t && l == 1u) {
			uint8_t cur = tlvs[pos + 3u];
			if (to_modem) {
				bool mapped_sim2 = false;
				uint8_t raw = rw_voice_unmap_call_id(cur, &mapped_sim2);
				if (mapped_sim2 && raw != 0u) {
					tlvs[pos + 3u] = raw;
					return true;
				}
			} else {
				uint8_t mid = rw_voice_map_call_id(cur, true);
				if (mid != 0u && mid != cur) {
					tlvs[pos + 3u] = mid;
					return true;
				}
			}
			return false;
		}
		pos += 3u + (uint32_t)l;
	}
	return false;
}

struct rw_dualsim_dds_state {
	uint8_t  dsds_en;
	uint8_t  dual_5g_sa;
	uint8_t  voice_id_remap;
	uint8_t  applied_dds;        /* 1 or 2 (default 1 = primary SIM) */
	uint8_t  pending_dds_valid;
	uint8_t  pending_dds;        /* 1 or 2 */
	uint8_t  pending_dds_cid;
	uint16_t pending_dds_txn;
	uint8_t  voice_call_depth[2];
	uint32_t dsd_0046_tx;
	uint32_t dsd_0046_ok;
	uint32_t dsd_0047_rx;
	uint32_t wds_00af_tx;
	uint32_t nas_0033_tx;
	uint32_t nas_0033_sa_clamped;
	uint32_t voice_0044_tx;
	uint32_t voice_id_mapped;
	uint32_t voice_id_unmapped;
};

static inline void
rw_dualsim_dds_state_init(struct rw_dualsim_dds_state *st)
{
	if (st == NULL) {
		return;
	}
	memset(st, 0, sizeof(*st));
	st->applied_dds = 1u;
}

static inline void
rw_dualsim_dds_reset_epoch(struct rw_dualsim_dds_state *st)
{
	if (st == NULL) {
		return;
	}
	st->pending_dds_valid = 0u;
	st->pending_dds = 0u;
	st->pending_dds_cid = 0u;
	st->pending_dds_txn = 0u;
	st->voice_call_depth[0] = 0u;
	st->voice_call_depth[1] = 0u;
	if (st->applied_dds != 1u && st->applied_dds != 2u) {
		st->applied_dds = 1u;
	}
}

/*
 * Update per-sub NAS 0x00a1 call depth (0=Start, 2=End, 4=Cancel) and evaluate
 * dual-SIM voice OR-gate without dropping active voice while the peer SIM is in-call.
 */
static inline bool
rw_dualsim_voice_depth_update(
    struct rw_dualsim_dds_state *st,
    bool is_sim2,
    uint32_t nas_a1_state,
    bool *out_prev_any,
    bool *out_now_any)
{
	uint32_t idx = is_sim2 ? 1u : 0u;
	bool prev_any;
	bool now_any;

	if (st == NULL) {
		return false;
	}
	prev_any = rw_adsp_voice_dual_active(
	    st->voice_call_depth[0] != 0u, st->voice_call_depth[1] != 0u);
	if (nas_a1_state == 0u) {
		if (st->voice_call_depth[idx] < 0xffu) {
			st->voice_call_depth[idx]++;
		}
	} else if (nas_a1_state == 2u || nas_a1_state == 4u) {
		if (st->voice_call_depth[idx] > 0u) {
			st->voice_call_depth[idx]--;
		}
	}
	now_any = rw_adsp_voice_dual_active(
	    st->voice_call_depth[0] != 0u, st->voice_call_depth[1] != 0u);
	if (out_prev_any != NULL) {
		*out_prev_any = prev_any;
	}
	if (out_now_any != NULL) {
		*out_now_any = now_any;
	}
	return now_any != prev_any;
}

#endif /* REDWOOD_DUALSIM_5G_CAND_H */
