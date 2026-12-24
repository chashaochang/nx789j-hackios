#ifndef REDWOOD_IOS_HYPER_CAND_H
#define REDWOOD_IOS_HYPER_CAND_H

/*
 * Candidate pure-integer kernel helpers for NX789J (SM8750 / w20 candidate),
 * adapted from melvincarroz/ios-hyper and OneiOS perceptual haptic routing:
 *   1. BT HCI translation: Apple vendor 0xFE29 (_BCM_OlympicLESetScanEnable) ->
 *      standard 0x2042 (LE Set Extended Scan Enable), live 0x2041 stop/params/restart,
 *      and 0x2035 random address deferral + 0x2036 auto-creation before 0x2037/0x2039.
 *   2. Perceptual integer haptic curve (strength^0.65) + single-half-wave zero-crossing
 *      pitch estimator for Awinic AW86927.
 *   3. Gamma-encoded MDSS DSPP PCC colour matrix conversion (Q32.32 linear -> Q1.15 PCC).
 *
 * STRICT INVARIANTS:
 *   - Zero float/double types or operations (FP_ARITH=0, -mgeneral-regs-only clean).
 *   - Zero 128-bit division (0 ___udivti3).
 *   - Zero kernel-only headers so it compiles under host ASan+UBSan -Werror.
 */
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>

/* ---- 1. BT HCI LE Scan (0xFE29 -> 0x2042) & Adv Set Addr (0x2035/0x2036) ---- */

#define RW_BT_H4_CMD            0x01u
#define RW_BT_H4_EVT            0x04u
#define RW_BT_EVT_CMD_COMPLETE  0x0eu
#define RW_BT_OP_RESET          0x0c03u
#define RW_BT_OP_SET_ADV_ADDR   0x2035u
#define RW_BT_OP_SET_ADV_PARAM  0x2036u
#define RW_BT_OP_SET_ADV_DATA   0x2037u
#define RW_BT_OP_SET_ADV_EN     0x2039u
#define RW_BT_OP_CLEAR_ADV_SETS 0x203du
#define RW_BT_OP_RM_ADV_SET     0x203cu
#define RW_BT_OP_EXT_SCAN_PARAM 0x2041u
#define RW_BT_OP_EXT_SCAN_EN    0x2042u
#define RW_BT_OP_APPLE_LE_SCAN  0xfe29u

#define RW_BT_ADV_SETS          16u

typedef enum {
	RW_BT_SCAN_IDLE = 0,
	RW_BT_SCAN_SWITCH = 1,
	RW_BT_SCAN_STOP = 2,
	RW_BT_SCAN_PARAMS = 3,
	RW_BT_SCAN_RESTART = 4,
} rw_bt_scan_stage_t;

typedef struct {
	bool scan_on;
	uint8_t filter_dup;
	rw_bt_scan_stage_t stage;
	uint8_t held_evt[32];
	uint32_t held_evt_len;
	uint8_t host_2041[260];
	uint32_t host_2041_len;
	uint8_t last_status;
	uint32_t ons;
	uint32_t offs;
	uint32_t restarts;
	uint32_t refused;
} rw_bt_le_scan_t;

static inline uint16_t
rw_bt_read_opcode(const uint8_t *cmd, uint32_t len)
{
	if (cmd == NULL || len < 4u || cmd[0] != RW_BT_H4_CMD) {
		return 0u;
	}
	return (uint16_t)((uint16_t)cmd[1] | ((uint16_t)cmd[2] << 8));
}

static inline uint32_t
rw_bt_build_cc(uint8_t *out, uint32_t cap, uint16_t op, uint8_t status, bool vendor_16b, uint8_t sub_op)
{
	uint32_t ev_len = vendor_16b ? 16u : 7u;
	if (out == NULL || cap < ev_len) {
		return 0u;
	}
	memset(out, 0, ev_len);
	out[0] = RW_BT_H4_EVT;
	out[1] = RW_BT_EVT_CMD_COMPLETE;
	out[2] = (uint8_t)(ev_len - 3u);
	out[3] = 0x01u;
	out[4] = (uint8_t)(op & 0xffu);
	out[5] = (uint8_t)((op >> 8) & 0xffu);
	out[6] = status;
	if (vendor_16b) {
		out[7] = sub_op;
	}
	return ev_len;
}

static inline void
rw_bt_scan_init(rw_bt_le_scan_t *s, uint8_t filter_dup)
{
	if (s == NULL) {
		return;
	}
	memset(s, 0, sizeof(*s));
	s->filter_dup = (filter_dup != 0u) ? 1u : 0u;
}

static inline uint32_t
rw_bt_scan_build_0x2042(bool enable, uint8_t filter_dup, uint8_t out_cmd[10])
{
	if (out_cmd == NULL) {
		return 0u;
	}
	out_cmd[0] = RW_BT_H4_CMD;
	out_cmd[1] = 0x42u;
	out_cmd[2] = 0x20u;
	out_cmd[3] = 0x06u;
	out_cmd[4] = enable ? 1u : 0u;
	out_cmd[5] = (filter_dup != 0u) ? 1u : 0u;
	out_cmd[6] = 0u;
	out_cmd[7] = 0u;
	out_cmd[8] = 0u;
	out_cmd[9] = 0u;
	return 10u;
}

static inline bool
rw_bt_scan_on_host_cmd(
    rw_bt_le_scan_t *s,
    const uint8_t *cmd,
    uint32_t len,
    uint8_t out_ctrl_cmd[260],
    uint32_t *out_ctrl_len)
{
	uint16_t op;
	if (out_ctrl_len != NULL) {
		*out_ctrl_len = 0u;
	}
	if (s == NULL || cmd == NULL || out_ctrl_cmd == NULL || out_ctrl_len == NULL) {
		return false;
	}
	op = rw_bt_read_opcode(cmd, len);
	if (op == RW_BT_OP_RESET) {
		s->scan_on = false;
		s->stage = RW_BT_SCAN_IDLE;
		s->held_evt_len = 0u;
		s->host_2041_len = 0u;
		return false;
	}
	if (s->stage != RW_BT_SCAN_IDLE) {
		return false;
	}
	if (op == RW_BT_OP_APPLE_LE_SCAN && len >= 5u) {
		uint32_t ev_len = rw_bt_build_cc(
		    s->held_evt, (uint32_t)sizeof(s->held_evt), op, 0u, true, cmd[4]);
		if (ev_len == 0u) {
			return false;
		}
		s->held_evt_len = ev_len;
		s->scan_on = (cmd[4] != 0u);
		if (s->scan_on) {
			s->ons++;
		} else {
			s->offs++;
		}
		s->stage = RW_BT_SCAN_SWITCH;
		*out_ctrl_len = rw_bt_scan_build_0x2042(s->scan_on, s->filter_dup, out_ctrl_cmd);
		return true;
	}
	if (op == RW_BT_OP_EXT_SCAN_PARAM && s->scan_on && len <= sizeof(s->host_2041)) {
		memcpy(s->host_2041, cmd, len);
		s->host_2041_len = len;
		s->restarts++;
		s->stage = RW_BT_SCAN_STOP;
		*out_ctrl_len = rw_bt_scan_build_0x2042(false, s->filter_dup, out_ctrl_cmd);
		return true;
	}
	return false;
}

static inline uint32_t
rw_bt_scan_on_ctrl_evt(
    rw_bt_le_scan_t *s,
    uint8_t *evt,
    uint32_t len,
    uint32_t evt_cap,
    uint8_t out_ctrl_cmd[260],
    uint32_t *out_ctrl_len)
{
	uint16_t op;
	if (out_ctrl_len != NULL) {
		*out_ctrl_len = 0u;
	}
	if (s == NULL || evt == NULL || out_ctrl_cmd == NULL || out_ctrl_len == NULL) {
		return len;
	}
	if (s->stage == RW_BT_SCAN_IDLE || len < 7u ||
	    evt[0] != RW_BT_H4_EVT || evt[1] != RW_BT_EVT_CMD_COMPLETE || evt[2] < 4u) {
		return len;
	}
	op = (uint16_t)((uint16_t)evt[4] | ((uint16_t)evt[5] << 8));
	if (s->stage == RW_BT_SCAN_PARAMS) {
		if (op != RW_BT_OP_EXT_SCAN_PARAM || len > sizeof(s->held_evt)) {
			return len;
		}
		memcpy(s->held_evt, evt, len);
		s->held_evt_len = len;
		s->stage = RW_BT_SCAN_RESTART;
		*out_ctrl_len = rw_bt_scan_build_0x2042(true, s->filter_dup, out_ctrl_cmd);
		return 0u;
	}
	if (op != RW_BT_OP_EXT_SCAN_EN) {
		return len;
	}
	s->last_status = evt[6];
	if (evt[6] != 0u && evt[6] != 0x0cu) {
		s->refused++;
	}
	if (s->stage == RW_BT_SCAN_STOP) {
		memcpy(out_ctrl_cmd, s->host_2041, s->host_2041_len);
		*out_ctrl_len = s->host_2041_len;
		s->host_2041_len = 0u;
		s->stage = RW_BT_SCAN_PARAMS;
		return 0u;
	}
	s->stage = RW_BT_SCAN_IDLE;
	if (s->held_evt_len == 0u || s->held_evt_len > evt_cap) {
		s->held_evt_len = 0u;
		return 0u;
	}
	memcpy(evt, s->held_evt, s->held_evt_len);
	uint32_t deliver = s->held_evt_len;
	s->held_evt_len = 0u;
	return deliver;
}

static inline uint32_t
rw_bt_scan_on_timeout(
    rw_bt_le_scan_t *s,
    uint8_t out_evt[32],
    uint32_t evt_cap,
    uint8_t out_ctrl_cmd[260],
    uint32_t *out_ctrl_len)
{
	uint32_t ev_len = 0u;
	if (out_ctrl_len != NULL) {
		*out_ctrl_len = 0u;
	}
	if (s == NULL || out_ctrl_cmd == NULL || out_ctrl_len == NULL) {
		return 0u;
	}
	if (s->stage == RW_BT_SCAN_STOP) {
		memcpy(out_ctrl_cmd, s->host_2041, s->host_2041_len);
		*out_ctrl_len = s->host_2041_len;
		s->host_2041_len = 0u;
		s->stage = RW_BT_SCAN_PARAMS;
		return 0u;
	}
	if ((s->stage == RW_BT_SCAN_SWITCH || s->stage == RW_BT_SCAN_RESTART) &&
	    out_evt != NULL && s->held_evt_len != 0u && s->held_evt_len <= evt_cap) {
		memcpy(out_evt, s->held_evt, s->held_evt_len);
		ev_len = s->held_evt_len;
	}
	s->held_evt_len = 0u;
	s->stage = RW_BT_SCAN_IDLE;
	return ev_len;
}

typedef struct {
	uint16_t made_mask;
	uint16_t pending_mask;
	uint8_t addr[RW_BT_ADV_SETS][6];
	int32_t params_set;
	uint8_t held_evt[16];
	uint32_t held_evt_len;
	bool ours_out;
	uint8_t ours_status;
	uint32_t kept;
	uint32_t sent;
	uint8_t chain[2][32];
	uint32_t chain_len[2];
	uint32_t chain_count;
	uint32_t chain_next;
	uint8_t host_held[260];
	uint32_t host_held_len;
	uint8_t chain_status[2];
	uint32_t made_here;
} rw_bt_adv_addr_t;

static inline void
rw_bt_adv_addr_init(rw_bt_adv_addr_t *s)
{
	if (s == NULL) {
		return;
	}
	memset(s, 0, sizeof(*s));
	s->params_set = -1;
}

static inline uint32_t
rw_bt_adv_addr_on_host_cmd(
    rw_bt_adv_addr_t *s, const uint8_t *cmd, uint32_t len, uint8_t out_evt[16], uint32_t evt_cap)
{
	uint16_t op;
	uint32_t set;
	if (s == NULL || cmd == NULL) {
		return 0u;
	}
	op = rw_bt_read_opcode(cmd, len);
	set = (len >= 5u) ? (uint32_t)cmd[4] : RW_BT_ADV_SETS;

	switch (op) {
	case RW_BT_OP_RESET:
	case RW_BT_OP_CLEAR_ADV_SETS:
		s->made_mask = 0u;
		s->pending_mask = 0u;
		s->params_set = -1;
		return 0u;
	case RW_BT_OP_RM_ADV_SET:
		if (set < RW_BT_ADV_SETS) {
			s->made_mask &= (uint16_t)~(1u << set);
			s->pending_mask &= (uint16_t)~(1u << set);
		}
		return 0u;
	case RW_BT_OP_SET_ADV_PARAM:
		s->params_set = (set < RW_BT_ADV_SETS) ? (int32_t)set : -1;
		return 0u;
	case RW_BT_OP_SET_ADV_ADDR:
		if (set >= RW_BT_ADV_SETS || len < 11u || cmd[3] < 7u ||
		    (s->made_mask & (1u << set)) != 0u) {
			return 0u;
		}
		memcpy(s->addr[set], cmd + 5u, 6u);
		s->pending_mask |= (uint16_t)(1u << set);
		s->kept++;
		return rw_bt_build_cc(out_evt, evt_cap, op, 0u, false, 0u);
	default:
		return 0u;
	}
}

static inline bool
rw_bt_adv_before_data_or_enable(
    rw_bt_adv_addr_t *s,
    const uint8_t *cmd,
    uint32_t len,
    uint8_t out_ctrl_cmd[32],
    uint32_t *out_ctrl_len)
{
	uint16_t op;
	uint32_t set;
	bool use_random;
	if (out_ctrl_len != NULL) {
		*out_ctrl_len = 0u;
	}
	if (s == NULL || cmd == NULL || out_ctrl_cmd == NULL || out_ctrl_len == NULL) {
		return false;
	}
	if (s->chain_count != 0u || len > sizeof(s->host_held)) {
		return false;
	}
	op = rw_bt_read_opcode(cmd, len);
	if (op == RW_BT_OP_SET_ADV_DATA && len >= 5u) {
		set = (uint32_t)cmd[4];
	} else if (op == RW_BT_OP_SET_ADV_EN && len >= 7u && cmd[4] == 1u && cmd[5] == 1u) {
		set = (uint32_t)cmd[6];
	} else {
		return false;
	}
	if (set >= RW_BT_ADV_SETS || (s->made_mask & (1u << set)) != 0u) {
		return false;
	}
	use_random = (s->pending_mask & (1u << set)) != 0u;
	memcpy(s->host_held, cmd, len);
	s->host_held_len = len;
	memset(s->chain[0], 0, 29u);
	/* 0x2036 LE Set Extended Advertising Parameters (legacy non-connectable 30..40 ms, ch 37/38/39) */
	s->chain[0][0] = RW_BT_H4_CMD;
	s->chain[0][1] = 0x36u;
	s->chain[0][2] = 0x20u;
	s->chain[0][3] = 25u;
	s->chain[0][4] = (uint8_t)set;
	s->chain[0][5] = 0x10u; /* ADV_NONCONN_IND */
	s->chain[0][6] = 0x00u;
	s->chain[0][7] = 0x30u; /* min 30 ms */
	s->chain[0][10] = 0x40u; /* max 40 ms */
	s->chain[0][13] = 0x07u; /* all 3 primary channels */
	s->chain[0][14] = use_random ? 0x01u : 0x00u;
	s->chain[0][22] = 0x7fu; /* max TX power: no preference */
	s->chain[0][23] = 0x01u; /* 1M primary PHY */
	s->chain[0][25] = 0x01u; /* 1M secondary PHY */
	s->chain_len[0] = 29u;
	s->chain_count = 1u;
	if (use_random) {
		s->chain[1][0] = RW_BT_H4_CMD;
		s->chain[1][1] = 0x35u;
		s->chain[1][2] = 0x20u;
		s->chain[1][3] = 7u;
		s->chain[1][4] = (uint8_t)set;
		memcpy(s->chain[1] + 5u, s->addr[set], 6u);
		s->chain_len[1] = 11u;
		s->chain_count = 2u;
		s->pending_mask &= (uint16_t)~(1u << set);
		s->sent++;
	}
	s->made_mask |= (uint16_t)(1u << set);
	s->made_here++;
	s->chain_next = 1u;
	memcpy(out_ctrl_cmd, s->chain[0], s->chain_len[0]);
	*out_ctrl_len = s->chain_len[0];
	return true;
}

static inline uint32_t
rw_bt_adv_addr_on_ctrl_evt(
    rw_bt_adv_addr_t *s,
    uint8_t *evt,
    uint32_t len,
    uint32_t evt_cap,
    uint8_t out_ctrl_cmd[260],
    uint32_t *out_ctrl_len)
{
	if (out_ctrl_len != NULL) {
		*out_ctrl_len = 0u;
	}
	if (s == NULL || evt == NULL || out_ctrl_cmd == NULL || out_ctrl_len == NULL) {
		return len;
	}
	if (len < 7u || evt[0] != RW_BT_H4_EVT || evt[1] != RW_BT_EVT_CMD_COMPLETE || evt[2] < 4u) {
		return len;
	}
	if (s->chain_count != 0u) {
		const uint8_t *cur = s->chain[s->chain_next - 1u];
		if (evt[4] == cur[1] && evt[5] == cur[2]) {
			s->chain_status[s->chain_next - 1u] = evt[6];
			if (s->chain_next < s->chain_count) {
				uint32_t clen = s->chain_len[s->chain_next];
				memcpy(out_ctrl_cmd, s->chain[s->chain_next], clen);
				*out_ctrl_len = clen;
				s->chain_next++;
			} else {
				memcpy(out_ctrl_cmd, s->host_held, s->host_held_len);
				*out_ctrl_len = s->host_held_len;
				s->chain_count = 0u;
				s->host_held_len = 0u;
			}
			return 0u;
		}
	}
	if (evt[4] == 0x35u && evt[5] == 0x20u && s->ours_out) {
		s->ours_out = false;
		s->ours_status = evt[6];
		if (s->held_evt_len == 0u || s->held_evt_len > evt_cap) {
			s->held_evt_len = 0u;
			return 0u;
		}
		memcpy(evt, s->held_evt, s->held_evt_len);
		uint32_t deliver = s->held_evt_len;
		s->held_evt_len = 0u;
		return deliver;
	}
	if (evt[4] == 0x36u && evt[5] == 0x20u && s->params_set >= 0) {
		uint32_t set = (uint32_t)s->params_set;
		s->params_set = -1;
		if (evt[6] != 0u) {
			return len;
		}
		s->made_mask |= (uint16_t)(1u << set);
		if ((s->pending_mask & (1u << set)) == 0u || s->ours_out || len > sizeof(s->held_evt)) {
			return len;
		}
		s->pending_mask &= (uint16_t)~(1u << set);
		memcpy(s->held_evt, evt, len);
		s->held_evt_len = len;
		out_ctrl_cmd[0] = RW_BT_H4_CMD;
		out_ctrl_cmd[1] = 0x35u;
		out_ctrl_cmd[2] = 0x20u;
		out_ctrl_cmd[3] = 7u;
		out_ctrl_cmd[4] = (uint8_t)set;
		memcpy(out_ctrl_cmd + 5u, s->addr[set], 6u);
		*out_ctrl_len = 11u;
		s->ours_out = true;
		s->sent++;
		return 0u;
	}
	return len;
}

/* ---- 2. Perceptual integer haptic curve (strength^0.65) & pitch estimator ---- */

#define RW_FEEL_FULL                32768u
#define RW_FEEL_MOST_QUARTER_DB     96u

static inline uint32_t
rw_feel_octaves_q8(uint32_t peak)
{
	uint32_t whole = 0u;
	if (peak == 0u) {
		peak = 1u;
	}
	if (peak >= RW_FEEL_FULL) {
		return 0u;
	}
	while ((peak << whole) < RW_FEEL_FULL && whole < 15u) {
		whole++;
	}
	return whole * 256u - (((peak << whole) - RW_FEEL_FULL) * 256u) / RW_FEEL_FULL;
}

/* Returns attenuation in quarter-dB (0..96) modeling strength^0.65. */
static inline uint32_t
rw_feel_attenuation_qdb(uint32_t peak)
{
	uint32_t qdb = (rw_feel_octaves_q8(peak) * 1565u) / (256u * 100u);
	return (qdb > RW_FEEL_MOST_QUARTER_DB) ? RW_FEEL_MOST_QUARTER_DB : qdb;
}

/*
 * Returns perceptual strength^0.65 scale in Q16 (0..65536) for linear strength in 0..32768
 * using integer-only 2^(qdb/24) approximation (zero float, zero ___udivti3, monotonic in strength).
 */
static inline uint32_t
rw_haptic_strength_perceptual_q16(uint32_t strength)
{
	static const uint16_t kSubOctQ15[24] = {
		32768u, 31835u, 30929u, 30048u, 29193u, 28362u, 27554u, 26770u,
		26008u, 25268u, 24548u, 23850u, 23170u, 22511u, 21870u, 21247u,
		20643u, 20055u, 19484u, 18929u, 18390u, 17867u, 17358u, 16864u,
	};
	if (strength == 0u) {
		return 0u;
	}
	if (strength >= RW_FEEL_FULL) {
		return 65536u;
	}
	uint32_t qdb = rw_feel_attenuation_qdb(strength);
	uint32_t octs = qdb / 24u;
	uint32_t rem = qdb % 24u;
	uint32_t scale_q15 = (octs < 16u) ? ((uint32_t)kSubOctQ15[rem] >> octs) : 0u;
	return scale_q15 << 1;
}

/*
 * Converts quarter-dB attenuation (0..96) into AW86927 linear gain [min_gain..top_gain]
 * using integer-only 2^(qdb/24) approximation (zero float, monotonic in peak).
 */
static inline uint8_t
rw_feel_aw86927_gain(uint32_t peak, uint8_t min_gain, uint8_t top_gain)
{
	if (top_gain == 0u) {
		return 0u;
	}
	if (min_gain > top_gain) {
		min_gain = top_gain;
	}
	if (peak == 0u) {
		return min_gain;
	}
	if (peak >= RW_FEEL_FULL) {
		return top_gain;
	}
	uint32_t scale_q16 = rw_haptic_strength_perceptual_q16(peak);
	uint32_t g = (scale_q16 * (uint32_t)top_gain + 32768u) >> 16;
	if (g < (uint32_t)min_gain) {
		g = (uint32_t)min_gain;
	}
	if (g > (uint32_t)top_gain) {
		g = (uint32_t)top_gain;
	}
	return (uint8_t)g;
}

typedef struct {
	uint32_t at;
	uint32_t peak;
	uint32_t begun;
	uint32_t first;
	uint32_t last;
	uint32_t passages;
	int32_t side;
} rw_feel_pitch_t;

static inline void
rw_feel_pitch_init(rw_feel_pitch_t *p)
{
	if (p != NULL) {
		memset(p, 0, sizeof(*p));
	}
}

static inline void
rw_feel_pitch_add(rw_feel_pitch_t *p, int32_t sample)
{
	if (p == NULL) {
		return;
	}
	uint32_t size = (sample < 0) ? (uint32_t)(-(int64_t)sample) : (uint32_t)sample;
	int32_t side = (sample < 0) ? -1 : 1;
	if (size > p->peak) {
		p->peak = size;
	}
	if (size > p->peak / 8u && side != p->side) {
		if (p->side != 0) {
			if (p->passages++ == 0u) {
				p->first = p->at;
			}
			p->last = p->at;
		} else {
			p->begun = p->at;
		}
		p->side = side;
	}
	p->at++;
}

static inline uint32_t
rw_feel_pitch_hz(const rw_feel_pitch_t *p, uint32_t rate_hz)
{
	if (p == NULL || rate_hz == 0u) {
		return 0u;
	}
	if (p->passages == 1u && p->first > p->begun) {
		return rate_hz / (2u * (p->first - p->begun));
	}
	if (p->passages < 2u || p->last <= p->first) {
		return 0u;
	}
	return (uint32_t)(((uint64_t)(p->passages - 1u) * (uint64_t)rate_hz) /
	    (2ULL * (uint64_t)(p->last - p->first)));
}

/* ---- 3. Gamma-encoded MDSS DSPP PCC colour matrix (Q32.32 linear -> Q1.15) ---- */

#define RW_COLOUR_ONE_Q32   (1LL << 32)
#define RW_COLOUR_PCC_Q15   (1u << 15)

static inline uint64_t
rw_colour_mul_q30(uint64_t a, uint64_t b)
{
	return (a * b) >> 30;
}

/* Encodes linear gain lin_q30 in [1/32, 1] as gamma^(1/2.2) Q1.15 (y^11 <= x^5). */
static inline uint32_t
rw_colour_encode_q15(uint32_t lin_q30)
{
	uint64_t x = (uint64_t)lin_q30;
	if (x > (1ULL << 30)) {
		x = (1ULL << 30);
	}
	uint64_t x2 = rw_colour_mul_q30(x, x);
	uint64_t want = rw_colour_mul_q30(rw_colour_mul_q30(x2, x2), x);
	uint32_t low = 0u;
	uint32_t high = RW_COLOUR_PCC_Q15;

	while (low < high) {
		uint32_t mid = (low + high + 1u) / 2u;
		uint64_t y = (uint64_t)mid << 15;
		uint64_t y2 = rw_colour_mul_q30(y, y);
		uint64_t y4 = rw_colour_mul_q30(y2, y2);
		uint64_t y11 = rw_colour_mul_q30(rw_colour_mul_q30(rw_colour_mul_q30(y4, y4), y2), y);
		if (y11 <= want) {
			low = mid;
		} else {
			high = mid - 1u;
		}
	}
	return low;
}

static inline bool
rw_colour_matrix_pcc(const int64_t in_q32[9], uint32_t out_q15[9], bool *out_neutral)
{
	uint32_t made[9];
	bool neutral = true;
	if (in_q32 == NULL || out_q15 == NULL || out_neutral == NULL) {
		return false;
	}
	for (uint32_t row = 0u; row < 3u; row++) {
		int64_t white = 0;
		int64_t positive = 0;
		for (uint32_t i = 0u; i < 3u; i++) {
			int64_t v = in_q32[3u * row + i];
			if (v > 4 * RW_COLOUR_ONE_Q32 || v < -4 * RW_COLOUR_ONE_Q32) {
				return false;
			}
			white += v;
			if (v > 0) {
				positive += v;
			}
		}
		if (white < RW_COLOUR_ONE_Q32 / 32 || white > 2 * RW_COLOUR_ONE_Q32 || positive <= 0) {
			return false;
		}
		uint32_t clamped_w = (uint32_t)((white > RW_COLOUR_ONE_Q32 ? RW_COLOUR_ONE_Q32 : white) >> 2);
		uint32_t gain = rw_colour_encode_q15(clamped_w);
		uint32_t left = gain;
		uint64_t pos_shr = (uint64_t)positive >> 8;
		if (pos_shr == 0ULL) {
			return false;
		}
		for (uint32_t i = 0u; i < 3u; i++) {
			int64_t v = in_q32[3u * row + i];
			if (v > 0 && i != row) {
				uint32_t share = (uint32_t)((((uint64_t)v >> 8) * (uint64_t)gain) / pos_shr);
				made[3u * row + i] = (share <= left) ? share : left;
			} else {
				made[3u * row + i] = 0u;
			}
			left -= made[3u * row + i];
		}
		made[3u * row + row] = left;
		for (uint32_t i = 0u; i < 3u; i++) {
			uint32_t want = (i == row) ? RW_COLOUR_PCC_Q15 : 0u;
			uint32_t is = made[3u * row + i];
			uint32_t diff = (is > want) ? (is - want) : (want - is);
			if (diff > RW_COLOUR_PCC_Q15 / 1024u) {
				neutral = false;
			}
		}
	}
	memcpy(out_q15, made, sizeof(made));
	*out_neutral = neutral;
	return true;
}

/* ---- 4. Verified SM8750 DPU 12.0 DSPP PCC Hardware Register Plan ---- */

#define RW_SM8750_MDSS_SIZE            0x94000u
#define RW_SM8750_MDP_OFF              0x1000u
#define RW_SM8750_DSPP_COUNT           2u
#define RW_SM8750_DSPP_OFF(n)          (RW_SM8750_MDP_OFF + 0x54000u + 0x2000u * (uint32_t)(n))
#define RW_SM8750_DSPP_PCC_OFF         0x1700u
#define RW_SM8750_DSPP_PCC_COEFF_OFF(idx) \
	(0x10u + 12u * ((uint32_t)(idx) % 3u) + 4u * ((uint32_t)(idx) / 3u))
#define RW_SM8750_CTL_OFF(ctl)         (RW_SM8750_MDP_OFF + 0x15000u + 0x1000u * (uint32_t)(ctl))
#define RW_SM8750_CTL_FLUSH_OFF        0x018u
#define RW_SM8750_CTL_DSPP_FLUSH_OFF(n) (0x13cu + 4u * (uint32_t)(n))
#define RW_SM8750_CTL_DSPP_FLUSH_PCC   (1u << 4)
#define RW_SM8750_CTL_FLUSH_DSPP       (1u << 29)
#define RW_SM8750_CTL_FLUSH_CTL        (1u << 17)

typedef struct {
	bool     valid;
	bool     neutral;
	uint32_t pcc_enable;
	uint32_t ctl_off;
	uint32_t dspp_mask;
	uint32_t dspp_off[RW_SM8750_DSPP_COUNT];
	uint32_t dspp_flush_off[RW_SM8750_DSPP_COUNT];
	uint32_t dspp_flush_val;
	uint32_t ctl_flush_bits;
	uint32_t coeff_off[9];
	uint32_t coeff_val[9];
} rw_sm8750_pcc_plan_t;

static inline uint32_t
rw_sm8750_kick_flush(uint32_t sc_flush, uint32_t old_ctl_flush)
{
	return sc_flush | (old_ctl_flush & RW_SM8750_CTL_FLUSH_DSPP);
}

static inline bool
rw_sm8750_build_pcc_plan(
    const int64_t in_q32[9],
    uint32_t ctl_idx,
    uint32_t dspp_mask,
    rw_sm8750_pcc_plan_t *plan)
{
	uint32_t pcc[9];
	bool neutral = true;

	if (plan == NULL || in_q32 == NULL || ctl_idx >= 6u) {
		return false;
	}
	memset(plan, 0, sizeof(*plan));
	if (!rw_colour_matrix_pcc(in_q32, pcc, &neutral)) {
		return false;
	}
	if ((dspp_mask & 0x3u) == 0u) {
		dspp_mask = 0x3u;
	}
	plan->valid = true;
	plan->neutral = neutral;
	plan->pcc_enable = neutral ? 0u : 1u;
	plan->ctl_off = RW_SM8750_CTL_OFF(ctl_idx);
	plan->dspp_mask = dspp_mask & 0x3u;
	for (uint32_t n = 0u; n < RW_SM8750_DSPP_COUNT; n++) {
		plan->dspp_off[n] = RW_SM8750_DSPP_OFF(n);
		plan->dspp_flush_off[n] = RW_SM8750_CTL_DSPP_FLUSH_OFF(n);
		if (plan->dspp_off[n] + RW_SM8750_DSPP_PCC_OFF + 0x90u > RW_SM8750_MDSS_SIZE) {
			memset(plan, 0, sizeof(*plan));
			return false;
		}
	}
	plan->dspp_flush_val = RW_SM8750_CTL_DSPP_FLUSH_PCC;
	plan->ctl_flush_bits = RW_SM8750_CTL_FLUSH_DSPP | RW_SM8750_CTL_FLUSH_CTL;
	for (uint32_t i = 0u; i < 9u; i++) {
		plan->coeff_off[i] = RW_SM8750_DSPP_PCC_COEFF_OFF(i);
		plan->coeff_val[i] = pcc[i];
	}
	return true;
}

#endif /* REDWOOD_IOS_HYPER_CAND_H */
