/* SPDX-License-Identifier: MIT */
/*
 * nx789j_ir.h -- SM8750 (NX789J RedMagic 10 Pro) PWM-over-SPI IR Blaster Driver.
 *
 * Verified directly against Android _b live DT, zte_ir.ko disassembly, and mainline Linux
 * gcc-sm8750.c / pinctrl-sm8750.c:
 *   - Controller : QUPv3 wrapper 2 (0x008c0000) SE2 (spi@888000, size 0x4000, irled@0)
 *   - MOSI pin   : TLMM GPIO 9 (qup2_se2_l1, func 1, 6 mA, bias-disable)
 *   - GCC clocks : vote reg 0x52010 (CORE bit0, S_AHB bit1, M_AHB bit2, S2 bit6),
 *                  S2 CBCR 0x1e27c, S2 cmd_rcgr 0x1e28c
 *   - Modulation : SPI clock = carrier_hz * 16 (default 38 kHz -> 608 kHz),
 *                  16-bit halfword per carrier cycle (mark = 0x00FF 50%-duty, space = 0x0000),
 *                  cycles = (us * carrier_hz + 500000) / 1000000, max 40,000 halfwords (80,000 B).
 */
#ifndef _NX789J_IR_H_
#define _NX789J_IR_H_

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#define NX789J_IR_CARRIER_DEFAULT_HZ   38000u
#define NX789J_IR_CARRIER_MIN_HZ       20000u
#define NX789J_IR_CARRIER_MAX_HZ       60000u
#define NX789J_IR_SAMPLES_PER_CYCLE    16u
#define NX789J_IR_MARK_WORD            0x00ffu
#define NX789J_IR_SPACE_WORD           0x0000u
#define NX789J_IR_MAX_HALFWORDS        40000u
#define NX789J_IR_MAX_BYTES            (NX789J_IR_MAX_HALFWORDS * 2u)
#define NX789J_IR_MAX_PATTERN_LEN      512u
#define NX789J_IR_MAX_DURATION_US      2000000u

/* Character device ioctl ABI (/dev/redwood-ir) */
#define RWIR_IOC_TX                    0x80046940UL /* _IOW('i', 0x40, struct rwir_tx_req) computed below */

struct rwir_tx_req {
	uint32_t carrier_hz;
	uint32_t count;
	uint32_t pattern_us[NX789J_IR_MAX_PATTERN_LEN];
};

#define RWIR_IOCTL_TRANSMIT            ((uint32_t)(0x80000000u | (((uint32_t)sizeof(struct rwir_tx_req) & 0x1fffu) << 16) | ((uint32_t)'i' << 8) | 0x40u))

/*
 * Pure-integer (FP_ARITH=0, 0 ___udivti3) carrier-to-SPI bitstream encoder.
 * Matches zte_ir.ko halfword modulation exactly:
 *   - Even indices (0, 2, ...): mark carrier bursts (0x00FF)
 *   - Odd indices  (1, 3, ...): space silence       (0x0000)
 * Returns total bytes written to out_buf (>0), or negative errno (<0) on invalid input/overflow.
 */
static inline int
nx789j_ir_encode_pattern(uint32_t carrier_hz, const uint32_t *pattern_us, uint32_t count,
    uint8_t *out_buf, uint32_t out_cap, uint32_t *out_cycles)
{
	if (pattern_us == NULL || out_buf == NULL || count == 0u ||
	    count > NX789J_IR_MAX_PATTERN_LEN) {
		return -22; /* -EINVAL */
	}
	if (carrier_hz < NX789J_IR_CARRIER_MIN_HZ ||
	    carrier_hz > NX789J_IR_CARRIER_MAX_HZ) {
		return -22;
	}
	uint64_t total_us = 0ULL;
	for (uint32_t i = 0u; i < count; i++) {
		total_us += (uint64_t)pattern_us[i];
		if (total_us > (uint64_t)NX789J_IR_MAX_DURATION_US) {
			return -22;
		}
	}
	uint32_t max_hw = out_cap / 2u;
	if (max_hw > NX789J_IR_MAX_HALFWORDS) {
		max_hw = NX789J_IR_MAX_HALFWORDS;
	}
	uint32_t written = 0u;
	for (uint32_t i = 0u; i < count; i++) {
		uint64_t cyc64 = ((uint64_t)pattern_us[i] * (uint64_t)carrier_hz + 500000ULL) / 1000000ULL;
		if (cyc64 > (uint64_t)(max_hw - written)) {
			return -7; /* -E2BIG */
		}
		uint32_t cyc = (uint32_t)cyc64;
		bool is_mark = ((i & 1u) == 0u);
		uint8_t hi = is_mark ? (uint8_t)(NX789J_IR_MARK_WORD >> 8) : 0u;
		uint8_t lo = is_mark ? (uint8_t)(NX789J_IR_MARK_WORD & 0xffu) : 0u;
		for (uint32_t c = 0u; c < cyc; c++) {
			uint32_t off = (written + c) * 2u;
			/* MSB-first SPI byte stream: 0x00, 0xFF (50% duty square wave per cycle) */
			out_buf[off] = hi;
			out_buf[off + 1u] = lo;
		}
		written += cyc;
	}
	if (out_cycles != NULL) {
		*out_cycles = written;
	}
	return (int)(written * 2u);
}

/* Encode a standard 38 kHz NEC IR frame (9000/4500 leader + 32-bit LSB-first + 560us stop). */
static inline uint32_t
nx789j_ir_build_nec(uint8_t addr, uint8_t cmd, uint32_t out_us[68])
{
	uint8_t bytes[4] = { addr, (uint8_t)~addr, cmd, (uint8_t)~cmd };
	uint32_t k = 0u;
	out_us[k++] = 9000u;
	out_us[k++] = 4500u;
	for (uint32_t b = 0u; b < 4u; b++) {
		for (uint32_t bit = 0u; bit < 8u; bit++) {
			out_us[k++] = 560u;
			out_us[k++] = ((bytes[b] >> bit) & 1u) ? 1690u : 560u;
		}
	}
	out_us[k++] = 560u;
	return k; /* 67 intervals */
}

#ifdef KERNEL
void nx789j_ir_init(void);
void nx789j_ir_quiesce(void);
#endif

#endif /* _NX789J_IR_H_ */
