/*
 * nx789j_triggers.c -- NX789J (RedMagic 10 Pro, SM8750) Dual 520 Hz Touch
 * Shoulder Triggers driver for Awinic AW96205 (chip ID 0x20226205).
 *
 * Verified directly from NX789J Android _b DT, aw9620x.ko disassembly, live
 * sysfs chip_info/reg dumps, and SM8750 sm8750.dtsi:
 *   - Shared rail : ldob9 (pm_humu_l9, 3.0 V via RPMh)
 *   - sar0 (L)    : 0x13 on qupv3_hub_i2c8 (0x9a0000), GPIO 206 SDA / 207 SCL,
 *                   IRQ GPIO 171 (0xab), channel_use_flag = 1
 *   - sar1 (R)    : 0x12 on qup2_se7 / i2c15 (0x89c000), GPIO 28 SDA / 29 SCL,
 *                   IRQ GPIO 182 (0xb6), channel_use_flag = 1
 *   - Wire format : 16-bit Big-Endian register addr + 32-bit Big-Endian value
 *                   (aw9620x_i2c_read @ 0x3ae8, aw9620x_i2c_write @ 0x1850)
 *   - Firmware    : factory MCU FW 0x00010008 resident in flash; NEVER reflashed
 *
 * HARD SAFETY REDLINES:
 *   1. Strict write whitelist (0xFF10, 0x4408, 0x1A00, 0x4414 only).
 *      NEVER erase, write, or probe MCU flash/ISP registers.
 *   2. Fail closed per IC if REG_CHIPID (0xFF00) != 0x20226205.
 *   3. Default OFF (Sleep mode 0x4408=2) at boot; ZERO polling timers and
 *      ZERO idle CPU wakeups when hw.nx789j_triggers_enable == 0 or panel dark.
 *   4. Always release any held virtual touch on disable, panel sleep, or
 *      shutdown/reboot quiesce so stuck touches are impossible.
 *   5. Restore original TLMM GPIO_CFG on failed probe or bus release.
 *   6. Pure integer arithmetic only (FP_ARITH=0, 0 ___udivti3).
 */
#ifndef HAKIOS_TRIGGERS_HOST_TEST
#include <kern/clock.h>
#include <kern/locks.h>
#include <kern/sched_prim.h>
#include <kern/thread.h>
#include <libkern/libkern.h>
#include <mach/mach_types.h>
#include <machine/machine_routines.h>
#include <pexpert/pexpert.h>
#include <sys/errno.h>
#include <sys/hakios_rpmh.h>
#include <sys/kauth.h>
#include <sys/nx789j_triggers.h>
#include <sys/proc.h>
#include <sys/redwood_input.h>
#include <sys/sysctl.h>
#include <sys/systm.h>
#else
#include <stdarg.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "nx789j_triggers.h"
#endif

#define TLMM_PHYS               0x0f100000UL
#define TLMM_SIZE_SM8750        0x102000UL
#define CFG_PULL_UP             3u
#define CFG_OUTPUT              (1u << 9)
#define TLMM_CFG_EGPIO_PRESENT  (1u << 11)      /* SM8750 eGPIO-capable pad */
#define TLMM_CFG_EGPIO_ENABLE   (1u << 12)      /* MUST set bit 12 so APPS TLMM owns pad */
#define CFG_I2C_PULL            (1u << 13)      /* SM8750 strong hub I2C pull-up */

#define TRIG_SAR0_SDA           206u
#define TRIG_SAR0_SCL           207u
#define TRIG_SAR0_IRQ           171u
#define TRIG_SAR0_PULL          (CFG_PULL_UP | CFG_I2C_PULL)

#define TRIG_SAR1_SDA           28u
#define TRIG_SAR1_SCL           29u
#define TRIG_SAR1_IRQ           182u
#define TRIG_SAR1_PULL          CFG_PULL_UP

#define TRIG_POLL_MS            2u      /* ~500 Hz active polling (AW96205 520 Hz) */
#define TRIG_REFRESH_TICKS      20u     /* 40 ms forced read even if IRQ idle */
#define TRIG_DIFF_TICKS         25u     /* 50 ms diff telemetry refresh while active */

/* ---- Pure Protocol Helpers (Shared With Host Tests) ---------------------------- */

bool
nx789j_trig_reg_write_allowed(uint16_t reg)
{
	switch (reg) {
	case NX789J_TRIG_REG_WAKE:      /* 0xFF10: wake from DeepSleep */
	case NX789J_TRIG_REG_CMD:       /* 0x4408: operation mode 1/2/3 */
	case NX789J_TRIG_REG_AOT_CAL:   /* 0x1A00: AOT calibration RMW | 0xFF00 */
	case NX789J_TRIG_REG_HOSTIRQEN: /* 0x4414: host IRQ mask */
		return true;
	default:
		return false;
	}
}

void
nx789j_trig_pack_write(uint8_t addr7, uint16_t reg, uint32_t val, uint8_t out[7])
{
	out[0] = (uint8_t)(addr7 << 1);
	out[1] = (uint8_t)((reg >> 8) & 0xffu);
	out[2] = (uint8_t)(reg & 0xffu);
	out[3] = (uint8_t)((val >> 24) & 0xffu);
	out[4] = (uint8_t)((val >> 16) & 0xffu);
	out[5] = (uint8_t)((val >> 8) & 0xffu);
	out[6] = (uint8_t)(val & 0xffu);
}

uint32_t
nx789j_trig_unpack_be32(const uint8_t in[4])
{
	return ((uint32_t)in[0] << 24) |
	       ((uint32_t)in[1] << 16) |
	       ((uint32_t)in[2] << 8) |
	       (uint32_t)in[3];
}

uint32_t
nx789j_trig_decode_stat0(uint32_t stat0)
{
	uint32_t b0 = stat0 & 1u;
	uint32_t b1 = (stat0 >> 8) & 1u;

	return b0 | (b1 << 1);
}

bool
nx789j_trig_stat_is_pressed(uint32_t state)
{
	return state == 1u || state == 3u;
}

int32_t
nx789j_trig_decode_diff(uint32_t raw)
{
	return (int32_t)raw / 1024;
}

static uint32_t
trig_px_to_norm(uint32_t px, uint32_t max_px)
{
	if (max_px == 0u) {
		return 0u;
	}
	if (px >= max_px) {
		px = max_px;
	}
	return (uint32_t)(((uint64_t)px * 65535ULL) / (uint64_t)max_px);
}

static bool
parse_u32_field(const char **pp, uint32_t *out, char expected_sep)
{
	const char *p = *pp;
	uint32_t val = 0u;
	bool any = false;

	while (*p == ' ' || *p == '\t') {
		p++;
	}
	while (*p >= '0' && *p <= '9') {
		uint32_t digit = (uint32_t)(*p - '0');

		any = true;
		if (val > 100000u) {
			val = 100000u;
		} else {
			val = val * 10u + digit;
		}
		p++;
	}
	if (!any) {
		return false;
	}
	while (*p == ' ' || *p == '\t') {
		p++;
	}
	if (expected_sep != '\0') {
		if (*p != expected_sep) {
			return false;
		}
		p++;
	} else if (*p != '\0' && *p != '\n' && *p != '\r') {
		return false;
	}
	*out = val;
	*pp = p;
	return true;
}

bool
nx789j_trig_parse_map(const char *s, uint32_t *lx, uint32_t *ly, uint32_t *rx, uint32_t *ry)
{
	uint32_t v0 = 0u, v1 = 0u, v2 = 0u, v3 = 0u;
	const char *p = s;

	if (s == NULL || lx == NULL || ly == NULL || rx == NULL || ry == NULL) {
		return false;
	}
	if (!parse_u32_field(&p, &v0, ',') ||
	    !parse_u32_field(&p, &v1, ',') ||
	    !parse_u32_field(&p, &v2, ',') ||
	    !parse_u32_field(&p, &v3, '\0')) {
		return false;
	}
	if (v0 >= NX789J_TRIG_FB_W) v0 = NX789J_TRIG_FB_W - 1u;
	if (v1 >= NX789J_TRIG_FB_H) v1 = NX789J_TRIG_FB_H - 1u;
	if (v2 >= NX789J_TRIG_FB_W) v2 = NX789J_TRIG_FB_W - 1u;
	if (v3 >= NX789J_TRIG_FB_H) v3 = NX789J_TRIG_FB_H - 1u;
	*lx = v0;
	*ly = v1;
	*rx = v2;
	*ry = v3;
	return true;
}

/* ---- Driver State -------------------------------------------------------------- */

struct trig_ic_cfg {
	uint8_t  addr7;
	uint8_t  slot;
	uint16_t pin_sda;
	uint16_t pin_scl;
	uint16_t pin_irq;
	uint32_t pull_flags;
};

static const struct trig_ic_cfg trig_cfgs[NX789J_TRIG_COUNT] = {
	{
		.addr7 = NX789J_TRIG_SAR0_ADDR,
		.slot = NX789J_TRIG_SLOT_LEFT,
		.pin_sda = TRIG_SAR0_SDA,
		.pin_scl = TRIG_SAR0_SCL,
		.pin_irq = TRIG_SAR0_IRQ,
		.pull_flags = TRIG_SAR0_PULL,
	},
	{
		.addr7 = NX789J_TRIG_SAR1_ADDR,
		.slot = NX789J_TRIG_SLOT_RIGHT,
		.pin_sda = TRIG_SAR1_SDA,
		.pin_scl = TRIG_SAR1_SCL,
		.pin_irq = TRIG_SAR1_IRQ,
		.pull_flags = TRIG_SAR1_PULL,
	},
};

struct trig_ic_state {
	bool     probed;
	bool     ready;
	bool     broken;
	bool     pressed;
	bool     pin_saved;
	int      mode;
	uint32_t chipid;
	uint32_t stat0;
	uint32_t last_state;
	int32_t  diff;
	uint32_t press_count;
	uint32_t i2c_err;
	uint32_t last_x;
	uint32_t last_y;
	uint32_t sda_cfg_orig;
	uint32_t scl_cfg_orig;
	uint32_t sda_io_orig;
	uint32_t scl_io_orig;
	uint32_t irq_cfg_orig;
};

struct trig_driver_state {
	bool                 inited;
	bool                 probed;
	bool                 ldob9_voted;
	bool                 leaving;
	bool                 dark_pause;
	bool                 hw_active;
	int                  enable_req;
	uint32_t             aot_req_seq;
	uint32_t             aot_done_seq;
	uint32_t             aot_count;
	uint32_t             map_lx;
	uint32_t             map_ly;
	uint32_t             map_rx;
	uint32_t             map_ry;
	uint32_t             poll_ticks;
	struct trig_ic_state ic[NX789J_TRIG_COUNT];
};

static struct trig_driver_state g_trig;

#ifdef HAKIOS_TRIGGERS_HOST_TEST

static const struct nx789j_trig_host_ops *g_host_ops = NULL;

static void
trig_delay_ms(uint32_t ms)
{
	if (g_host_ops != NULL && g_host_ops->delay_ms != NULL) {
		g_host_ops->delay_ms(ms);
	}
}

static bool
trig_irq_asserted(uint32_t idx)
{
	if (g_host_ops != NULL && g_host_ops->irq_asserted != NULL) {
		return g_host_ops->irq_asserted(idx);
	}
	return false;
}

static void
trig_touch_emit(uint32_t type, uint32_t slot, uint32_t norm_x, uint32_t norm_y)
{
	if (g_host_ops != NULL && g_host_ops->touch_emit != NULL) {
		g_host_ops->touch_emit(type, slot, norm_x, norm_y);
	}
}

static bool
trig_vote_ldob9(bool enable)
{
	if (g_host_ops != NULL && g_host_ops->reg_vote_ldob9 != NULL) {
		return g_host_ops->reg_vote_ldob9(enable) == 0;
	}
	return true;
}

static int
trig_i2c_read(uint32_t idx, uint16_t reg, uint32_t *val)
{
	if (idx >= NX789J_TRIG_COUNT || val == NULL) {
		return -1;
	}
	if (g_host_ops == NULL || g_host_ops->i2c_read == NULL) {
		return -1;
	}
	return g_host_ops->i2c_read(idx, trig_cfgs[idx].addr7, reg, val);
}

static int
trig_i2c_write(uint32_t idx, uint16_t reg, uint32_t val)
{
	if (idx >= NX789J_TRIG_COUNT || !nx789j_trig_reg_write_allowed(reg)) {
		return -1;
	}
	if (g_host_ops == NULL || g_host_ops->i2c_write == NULL) {
		return -1;
	}
	return g_host_ops->i2c_write(idx, trig_cfgs[idx].addr7, reg, val);
}

#else /* !HAKIOS_TRIGGERS_HOST_TEST */

extern vm_offset_t ml_io_map(vm_offset_t phys_addr, vm_size_t size);

static vm_offset_t trig_tlmm = 0;
static LCK_GRP_DECLARE(trig_lck_grp, "nx789j_triggers");
static LCK_MTX_DECLARE(trig_lock, &trig_lck_grp);
static int trig_wake_chan = 0;
static bool trig_thread_started = false;

static inline uint32_t
tlmm_rd(vm_offset_t addr)
{
	return *(volatile uint32_t *)addr;
}

static inline void
tlmm_wr(vm_offset_t addr, uint32_t val)
{
	*(volatile uint32_t *)addr = val;
	__builtin_arm_dsb(0xf);
}

#define GPIO_CFG(n) (trig_tlmm + 0x1000UL * (n))
#define GPIO_IO(n)  (trig_tlmm + 0x1000UL * (n) + 4UL)

static void
trig_spin_us(uint32_t us)
{
	uint64_t until = 0ULL;

	nanoseconds_to_absolutetime((uint64_t)us * NSEC_PER_USEC, &until);
	until += mach_absolute_time();
	while (mach_absolute_time() < until) {
	}
}

static void
trig_delay_ms(uint32_t ms)
{
	if (g_trig.leaving) {
		trig_spin_us(ms * 1000u);
	} else {
		delay_for_interval(ms, NSEC_PER_MSEC);
	}
}

static bool
trig_tlmm_map(void)
{
	if (trig_tlmm != 0) {
		return true;
	}
	trig_tlmm = ml_io_map(TLMM_PHYS, TLMM_SIZE_SM8750);
	return trig_tlmm != 0;
}

static inline uint32_t
tlmm_with_egpio(uint32_t orig_cfg, uint32_t val)
{
	uint32_t egpio = (orig_cfg & TLMM_CFG_EGPIO_PRESENT) ?
	    (TLMM_CFG_EGPIO_PRESENT | TLMM_CFG_EGPIO_ENABLE) : 0u;

	return val | egpio;
}

static inline void
bb_line(uint16_t pin, uint32_t orig_cfg, uint32_t pull, bool high)
{
	tlmm_wr(GPIO_IO(pin), 0u);
	tlmm_wr(GPIO_CFG(pin), tlmm_with_egpio(orig_cfg, pull | (high ? 0u : CFG_OUTPUT)));
}

static inline bool
bb_level(uint16_t pin)
{
	return (tlmm_rd(GPIO_IO(pin)) & 1u) != 0u;
}

static inline void
bb_half_bit(void)
{
	trig_spin_us(3u); /* ~150 kHz open-drain bit-bang */
}

static void
bb_start(uint16_t sda, uint32_t sda_orig, uint16_t scl, uint32_t scl_orig, uint32_t pull)
{
	bb_line(sda, sda_orig, pull, true);
	bb_line(scl, scl_orig, pull, true);
	bb_half_bit();
	bb_line(sda, sda_orig, pull, false);
	bb_half_bit();
	bb_line(scl, scl_orig, pull, false);
	bb_half_bit();
}

static void
bb_stop(uint16_t sda, uint32_t sda_orig, uint16_t scl, uint32_t scl_orig, uint32_t pull)
{
	bb_line(sda, sda_orig, pull, false);
	bb_half_bit();
	bb_line(scl, scl_orig, pull, true);
	for (unsigned s = 0u; !bb_level(scl) && s < 160u; s++) {
		bb_half_bit();
	}
	bb_half_bit();
	bb_line(sda, sda_orig, pull, true);
	bb_half_bit();
}

static bool
bb_bit(uint16_t sda, uint32_t sda_orig, uint16_t scl, uint32_t scl_orig, uint32_t pull, bool out)
{
	bool in;

	bb_line(sda, sda_orig, pull, out);
	bb_half_bit();
	bb_line(scl, scl_orig, pull, true);
	for (unsigned s = 0u; !bb_level(scl) && s < 160u; s++) {
		bb_half_bit(); /* clock stretch up to ~480 us */
	}
	bb_half_bit();
	in = bb_level(sda);
	bb_line(scl, scl_orig, pull, false);
	return in;
}

static bool
bb_write_byte(uint16_t sda, uint32_t sda_orig, uint16_t scl, uint32_t scl_orig, uint32_t pull, uint8_t byte)
{
	for (int b = 7; b >= 0; b--) {
		(void)bb_bit(sda, sda_orig, scl, scl_orig, pull, ((byte >> b) & 1u) != 0u);
	}
	return !bb_bit(sda, sda_orig, scl, scl_orig, pull, true); /* ACK is low */
}

static uint8_t
bb_read_byte(uint16_t sda, uint32_t sda_orig, uint16_t scl, uint32_t scl_orig, uint32_t pull, bool ack_more)
{
	uint8_t byte = 0u;

	for (int b = 7; b >= 0; b--) {
		byte = (uint8_t)((byte << 1) | (bb_bit(sda, sda_orig, scl, scl_orig, pull, true) ? 1u : 0u));
	}
	(void)bb_bit(sda, sda_orig, scl, scl_orig, pull, !ack_more);
	return byte;
}

static void
bb_recover(uint16_t sda, uint32_t sda_orig, uint16_t scl, uint32_t scl_orig, uint32_t pull)
{
	bb_line(sda, sda_orig, pull, true);
	for (unsigned i = 0u; i < 9u && !bb_level(sda); i++) {
		bb_line(scl, scl_orig, pull, false);
		bb_half_bit();
		bb_line(scl, scl_orig, pull, true);
		bb_half_bit();
	}
	bb_stop(sda, sda_orig, scl, scl_orig, pull);
}

static bool
bb_take(uint32_t idx, uint32_t *t_cfg, uint32_t *t_io)
{
	const struct trig_ic_cfg *cfg = &trig_cfgs[idx];
	struct trig_ic_state *ic = &g_trig.ic[idx];

	if (!trig_tlmm_map()) {
		return false;
	}
	t_cfg[0] = tlmm_rd(GPIO_CFG(cfg->pin_sda));
	t_cfg[1] = tlmm_rd(GPIO_CFG(cfg->pin_scl));
	t_io[0] = tlmm_rd(GPIO_IO(cfg->pin_sda));
	t_io[1] = tlmm_rd(GPIO_IO(cfg->pin_scl));
	if (!ic->pin_saved) {
		ic->sda_cfg_orig = t_cfg[0];
		ic->scl_cfg_orig = t_cfg[1];
		ic->sda_io_orig = t_io[0];
		ic->scl_io_orig = t_io[1];
		ic->irq_cfg_orig = tlmm_rd(GPIO_CFG(cfg->pin_irq));
		ic->pin_saved = true;
	}
	bb_line(cfg->pin_sda, ic->sda_cfg_orig, cfg->pull_flags, true);
	bb_line(cfg->pin_scl, ic->scl_cfg_orig, cfg->pull_flags, true);
	bb_half_bit();
	if (!bb_level(cfg->pin_sda) || !bb_level(cfg->pin_scl)) {
		trig_spin_us(15u);
	}
	if (!bb_level(cfg->pin_sda)) {
		bb_recover(cfg->pin_sda, ic->sda_cfg_orig, cfg->pin_scl, ic->scl_cfg_orig, cfg->pull_flags);
		trig_spin_us(10u);
	}
	if (!bb_level(cfg->pin_sda) || !bb_level(cfg->pin_scl)) {
		tlmm_wr(GPIO_IO(cfg->pin_sda), t_io[0] & 2u);
		tlmm_wr(GPIO_IO(cfg->pin_scl), t_io[1] & 2u);
		tlmm_wr(GPIO_CFG(cfg->pin_sda), t_cfg[0]);
		tlmm_wr(GPIO_CFG(cfg->pin_scl), t_cfg[1]);
		return false;
	}
	return true;
}

static void
bb_give_back(uint32_t idx, const uint32_t *t_cfg, const uint32_t *t_io)
{
	const struct trig_ic_cfg *cfg = &trig_cfgs[idx];

	tlmm_wr(GPIO_IO(cfg->pin_sda), t_io[0] & 2u);
	tlmm_wr(GPIO_IO(cfg->pin_scl), t_io[1] & 2u);
	tlmm_wr(GPIO_CFG(cfg->pin_sda), t_cfg[0]);
	tlmm_wr(GPIO_CFG(cfg->pin_scl), t_cfg[1]);
}

static void
trig_restore_orig_pins(uint32_t idx)
{
	const struct trig_ic_cfg *cfg = &trig_cfgs[idx];
	struct trig_ic_state *ic = &g_trig.ic[idx];

	if (!ic->pin_saved || trig_tlmm == 0) {
		return;
	}
	tlmm_wr(GPIO_IO(cfg->pin_sda), ic->sda_io_orig & 2u);
	tlmm_wr(GPIO_IO(cfg->pin_scl), ic->scl_io_orig & 2u);
	tlmm_wr(GPIO_CFG(cfg->pin_sda), ic->sda_cfg_orig);
	tlmm_wr(GPIO_CFG(cfg->pin_scl), ic->scl_cfg_orig);
	tlmm_wr(GPIO_CFG(cfg->pin_irq), ic->irq_cfg_orig);
}

static int
trig_i2c_read(uint32_t idx, uint16_t reg, uint32_t *val)
{
	const struct trig_ic_cfg *cfg;
	struct trig_ic_state *ic;
	uint32_t t_cfg[2], t_io[2];
	uint8_t buf[4];
	int rc = EIO;

	if (idx >= NX789J_TRIG_COUNT || val == NULL) {
		return EINVAL;
	}
	cfg = &trig_cfgs[idx];
	ic = &g_trig.ic[idx];
	if (!bb_take(idx, t_cfg, t_io)) {
		return EBUSY;
	}
	bb_start(cfg->pin_sda, ic->sda_cfg_orig, cfg->pin_scl, ic->scl_cfg_orig, cfg->pull_flags);
	if (bb_write_byte(cfg->pin_sda, ic->sda_cfg_orig, cfg->pin_scl, ic->scl_cfg_orig, cfg->pull_flags, (uint8_t)(cfg->addr7 << 1)) &&
	    bb_write_byte(cfg->pin_sda, ic->sda_cfg_orig, cfg->pin_scl, ic->scl_cfg_orig, cfg->pull_flags, (uint8_t)((reg >> 8) & 0xffu)) &&
	    bb_write_byte(cfg->pin_sda, ic->sda_cfg_orig, cfg->pin_scl, ic->scl_cfg_orig, cfg->pull_flags, (uint8_t)(reg & 0xffu))) {
		bb_start(cfg->pin_sda, ic->sda_cfg_orig, cfg->pin_scl, ic->scl_cfg_orig, cfg->pull_flags);
		if (bb_write_byte(cfg->pin_sda, ic->sda_cfg_orig, cfg->pin_scl, ic->scl_cfg_orig, cfg->pull_flags,
		    (uint8_t)((cfg->addr7 << 1) | 1u))) {
			buf[0] = bb_read_byte(cfg->pin_sda, ic->sda_cfg_orig, cfg->pin_scl, ic->scl_cfg_orig, cfg->pull_flags, true);
			buf[1] = bb_read_byte(cfg->pin_sda, ic->sda_cfg_orig, cfg->pin_scl, ic->scl_cfg_orig, cfg->pull_flags, true);
			buf[2] = bb_read_byte(cfg->pin_sda, ic->sda_cfg_orig, cfg->pin_scl, ic->scl_cfg_orig, cfg->pull_flags, true);
			buf[3] = bb_read_byte(cfg->pin_sda, ic->sda_cfg_orig, cfg->pin_scl, ic->scl_cfg_orig, cfg->pull_flags, false);
			*val = nx789j_trig_unpack_be32(buf);
			rc = 0;
		}
	}
	bb_stop(cfg->pin_sda, ic->sda_cfg_orig, cfg->pin_scl, ic->scl_cfg_orig, cfg->pull_flags);
	bb_give_back(idx, t_cfg, t_io);
	return rc;
}

static int
trig_i2c_write(uint32_t idx, uint16_t reg, uint32_t val)
{
	const struct trig_ic_cfg *cfg;
	struct trig_ic_state *ic;
	uint32_t t_cfg[2], t_io[2];
	uint8_t pkt[7];
	int rc = EIO;

	if (idx >= NX789J_TRIG_COUNT || !nx789j_trig_reg_write_allowed(reg)) {
		return EPERM;
	}
	cfg = &trig_cfgs[idx];
	ic = &g_trig.ic[idx];
	nx789j_trig_pack_write(cfg->addr7, reg, val, pkt);
	if (!bb_take(idx, t_cfg, t_io)) {
		return EBUSY;
	}
	bb_start(cfg->pin_sda, ic->sda_cfg_orig, cfg->pin_scl, ic->scl_cfg_orig, cfg->pull_flags);
	if (bb_write_byte(cfg->pin_sda, ic->sda_cfg_orig, cfg->pin_scl, ic->scl_cfg_orig, cfg->pull_flags, pkt[0]) &&
	    bb_write_byte(cfg->pin_sda, ic->sda_cfg_orig, cfg->pin_scl, ic->scl_cfg_orig, cfg->pull_flags, pkt[1]) &&
	    bb_write_byte(cfg->pin_sda, ic->sda_cfg_orig, cfg->pin_scl, ic->scl_cfg_orig, cfg->pull_flags, pkt[2]) &&
	    bb_write_byte(cfg->pin_sda, ic->sda_cfg_orig, cfg->pin_scl, ic->scl_cfg_orig, cfg->pull_flags, pkt[3]) &&
	    bb_write_byte(cfg->pin_sda, ic->sda_cfg_orig, cfg->pin_scl, ic->scl_cfg_orig, cfg->pull_flags, pkt[4]) &&
	    bb_write_byte(cfg->pin_sda, ic->sda_cfg_orig, cfg->pin_scl, ic->scl_cfg_orig, cfg->pull_flags, pkt[5]) &&
	    bb_write_byte(cfg->pin_sda, ic->sda_cfg_orig, cfg->pin_scl, ic->scl_cfg_orig, cfg->pull_flags, pkt[6])) {
		rc = 0;
	}
	bb_stop(cfg->pin_sda, ic->sda_cfg_orig, cfg->pin_scl, ic->scl_cfg_orig, cfg->pull_flags);
	bb_give_back(idx, t_cfg, t_io);
	return rc;
}

static bool
trig_irq_asserted(uint32_t idx)
{
	if (idx >= NX789J_TRIG_COUNT || !trig_tlmm_map()) {
		return false;
	}
	return !bb_level(trig_cfgs[idx].pin_irq); /* active low */
}

static void
trig_touch_emit(uint32_t type, uint32_t slot, uint32_t norm_x, uint32_t norm_y)
{
	uint32_t ev_type = (type == 0u) ? REDWOOD_TOUCH_DOWN : REDWOOD_TOUCH_UP;

	redwood_touch_inject_stamped(ev_type, slot, norm_x, norm_y, 0ULL);
}

static bool
trig_vote_ldob9(bool enable)
{
	return hakios_rpmh_regulator("ldob9", enable ? 3000u : 0u, enable, 7u);
}

#endif /* !HAKIOS_TRIGGERS_HOST_TEST */

/* ---- Shared State Machine ------------------------------------------------------ */

static void
trig_init_defaults(void)
{
	memset(&g_trig, 0, sizeof(g_trig));
	g_trig.map_lx = NX789J_TRIG_DEFAULT_LX;
	g_trig.map_ly = NX789J_TRIG_DEFAULT_LY;
	g_trig.map_rx = NX789J_TRIG_DEFAULT_RX;
	g_trig.map_ry = NX789J_TRIG_DEFAULT_RY;
	g_trig.inited = true;
}

static void
trig_release_ic(uint32_t idx)
{
	struct trig_ic_state *ic = &g_trig.ic[idx];

	if (!ic->pressed) {
		return;
	}
	ic->pressed = false;
	ic->last_state = 0u;
	trig_touch_emit(1u /* UP */, trig_cfgs[idx].slot, ic->last_x, ic->last_y);
}

static void
trig_release_all(void)
{
	for (uint32_t i = 0u; i < NX789J_TRIG_COUNT; i++) {
		trig_release_ic(i);
	}
}

static void
trig_ic_coords(uint32_t idx, uint32_t *nx, uint32_t *ny)
{
	uint32_t px = (idx == 0u) ? g_trig.map_lx : g_trig.map_rx;
	uint32_t py = (idx == 0u) ? g_trig.map_ly : g_trig.map_ry;

	*nx = trig_px_to_norm(px, NX789J_TRIG_FB_W - 1u);
	*ny = trig_px_to_norm(py, NX789J_TRIG_FB_H - 1u);
}

static int
trig_aot_ic(uint32_t idx)
{
	struct trig_ic_state *ic = &g_trig.ic[idx];
	uint32_t val = 0u;
	int rc;

	if (!ic->ready || ic->broken) {
		return -1;
	}
	rc = trig_i2c_read(idx, NX789J_TRIG_REG_AOT_CAL, &val);
	if (rc != 0) {
		ic->i2c_err++;
		return rc;
	}
	rc = trig_i2c_write(idx, NX789J_TRIG_REG_AOT_CAL, val | NX789J_TRIG_AOT_MASK);
	if (rc != 0) {
		ic->i2c_err++;
	}
	return rc;
}

static int
trig_set_mode_ic(uint32_t idx, int target_mode)
{
	struct trig_ic_state *ic = &g_trig.ic[idx];
	uint32_t irqsrc = 0u;
	int rc;

	if (!ic->ready || ic->broken) {
		return -1;
	}
	if (target_mode == NX789J_TRIG_MODE_ACTIVE) {
		if (ic->mode == NX789J_TRIG_MODE_ACTIVE) {
			return 0;
		}
		if (ic->mode == NX789J_TRIG_MODE_DEEPSLEEP) {
			rc = trig_i2c_write(idx, NX789J_TRIG_REG_WAKE, 1u);
			if (rc != 0) {
				ic->i2c_err++;
				return rc;
			}
			trig_delay_ms(5u);
		}
		rc = trig_i2c_read(idx, NX789J_TRIG_REG_HOSTIRQSRC, &irqsrc);
		if (rc != 0) {
			ic->i2c_err++;
			return rc;
		}
		rc = trig_i2c_write(idx, NX789J_TRIG_REG_CMD, (uint32_t)NX789J_TRIG_MODE_ACTIVE);
		if (rc != 0) {
			ic->i2c_err++;
			return rc;
		}
		/* Matches aw9620x_mode_operation_set @ 0x923c..0x924c */
		(void)trig_aot_ic(idx);
		ic->mode = NX789J_TRIG_MODE_ACTIVE;
		return 0;
	}

	/* Entering Sleep or DeepSleep: guarantee no stuck virtual finger */
	trig_release_ic(idx);
	if (ic->mode == target_mode) {
		return 0;
	}
	if (target_mode == NX789J_TRIG_MODE_SLEEP && ic->mode == NX789J_TRIG_MODE_DEEPSLEEP) {
		rc = trig_i2c_write(idx, NX789J_TRIG_REG_WAKE, 1u);
		if (rc != 0) {
			ic->i2c_err++;
			return rc;
		}
		trig_delay_ms(5u);
	}
	rc = trig_i2c_write(idx, NX789J_TRIG_REG_CMD, (uint32_t)target_mode);
	if (rc != 0) {
		ic->i2c_err++;
		return rc;
	}
	ic->mode = target_mode;
	return 0;
}

static void
trig_probe_ic(uint32_t idx)
{
	struct trig_ic_state *ic = &g_trig.ic[idx];
	uint32_t chipid = 0u, irqsrc = 0u, stat0 = 0u, diff_raw = 0u;
	int rc;

	if (ic->probed) {
		return;
	}
	ic->probed = true;
	rc = trig_i2c_read(idx, NX789J_TRIG_REG_CHIPID, &chipid);
	if (rc != 0 || chipid != NX789J_TRIG_CHIPID_AW96205) {
		/* Retry once after DeepSleep wake pulse (0xFF10 = 1). */
		if (trig_i2c_write(idx, NX789J_TRIG_REG_WAKE, 1u) == 0) {
			trig_delay_ms(5u);
			chipid = 0u;
			rc = trig_i2c_read(idx, NX789J_TRIG_REG_CHIPID, &chipid);
		}
	}
	ic->chipid = chipid;
	if (rc != 0 || chipid != NX789J_TRIG_CHIPID_AW96205) {
		ic->ready = false;
		ic->broken = true;
		ic->i2c_err++;
#ifndef HAKIOS_TRIGGERS_HOST_TEST
		trig_restore_orig_pins(idx);
		printf("nx789j_triggers: sar%u probe failed (rc=%d chipid=0x%08x sda=%u scl=%u)\n",
		    idx, rc, chipid, trig_cfgs[idx].pin_sda, trig_cfgs[idx].pin_scl);
#endif
		return;
	}

	ic->ready = true;
	ic->broken = false;
	(void)trig_i2c_read(idx, NX789J_TRIG_REG_HOSTIRQSRC, &irqsrc);
	if (trig_i2c_read(idx, NX789J_TRIG_REG_STAT0, &stat0) == 0) {
		ic->stat0 = stat0;
		ic->last_state = nx789j_trig_decode_stat0(stat0);
	}
	if (trig_i2c_read(idx, NX789J_TRIG_REG_DIFF_CH0, &diff_raw) == 0) {
		ic->diff = nx789j_trig_decode_diff(diff_raw);
	}
	/* Default to Sleep mode at boot for zero idle power / polling. */
	if (trig_i2c_write(idx, NX789J_TRIG_REG_CMD, (uint32_t)NX789J_TRIG_MODE_SLEEP) == 0) {
		ic->mode = NX789J_TRIG_MODE_SLEEP;
	}
#ifndef HAKIOS_TRIGGERS_HOST_TEST
	/* Ensure IRQ pin is configured as input with pull-up (no output drive). */
	if (trig_tlmm_map()) {
		tlmm_wr(GPIO_CFG(trig_cfgs[idx].pin_irq),
		    tlmm_with_egpio(ic->irq_cfg_orig, CFG_PULL_UP));
	}
	printf("nx789j_triggers: sar%u AW96205 ready (addr=0x%02x chipid=0x%08x sda=%u scl=%u irq=%u diff=%d)\n",
	    idx, trig_cfgs[idx].addr7, ic->chipid,
	    trig_cfgs[idx].pin_sda, trig_cfgs[idx].pin_scl, trig_cfgs[idx].pin_irq, ic->diff);
#endif
}

static void
trig_probe_all(void)
{
	if (g_trig.probed) {
		return;
	}
	if (!g_trig.ldob9_voted) {
		g_trig.ldob9_voted = trig_vote_ldob9(true);
		trig_delay_ms(5u);
	}
	for (uint32_t i = 0u; i < NX789J_TRIG_COUNT; i++) {
		trig_probe_ic(i);
	}
	g_trig.probed = true;
}

static void
trig_sync_hw_mode(void)
{
	bool want_active = (g_trig.enable_req != 0) && !g_trig.dark_pause && !g_trig.leaving;

	if (want_active && !g_trig.probed) {
		trig_probe_all();
	}
	if (want_active == g_trig.hw_active) {
		return;
	}
	if (want_active) {
		bool any_ok = false;

		for (uint32_t i = 0u; i < NX789J_TRIG_COUNT; i++) {
			if (g_trig.ic[i].ready && trig_set_mode_ic(i, NX789J_TRIG_MODE_ACTIVE) == 0) {
				any_ok = true;
			}
		}
		g_trig.hw_active = any_ok;
		g_trig.poll_ticks = 0u;
	} else {
		trig_release_all();
		for (uint32_t i = 0u; i < NX789J_TRIG_COUNT; i++) {
			if (g_trig.ic[i].ready) {
				(void)trig_set_mode_ic(i, NX789J_TRIG_MODE_SLEEP);
			}
		}
		g_trig.hw_active = false;
	}
}

static void
trig_poll_ic(uint32_t idx, bool force_read, bool read_diff)
{
	struct trig_ic_state *ic = &g_trig.ic[idx];
	uint32_t irqsrc = 0u, stat0 = 0u, state, diff_raw = 0u;
	bool pressed;
	bool should_read = force_read || trig_irq_asserted(idx);

	if (!ic->ready || ic->broken) {
		return;
	}
	if (should_read) {
		if (trig_i2c_read(idx, NX789J_TRIG_REG_HOSTIRQSRC, &irqsrc) != 0) {
			ic->i2c_err++;
			return;
		}
		if (trig_i2c_read(idx, NX789J_TRIG_REG_STAT0, &stat0) != 0) {
			ic->i2c_err++;
			return;
		}
		ic->stat0 = stat0;
		state = nx789j_trig_decode_stat0(stat0);
		pressed = nx789j_trig_stat_is_pressed(state);
		if (pressed != ic->pressed) {
			uint32_t nx = 0u, ny = 0u;

			trig_ic_coords(idx, &nx, &ny);
			if (pressed) {
				ic->last_x = nx;
				ic->last_y = ny;
				ic->pressed = true;
				ic->press_count++;
				trig_touch_emit(0u /* DOWN */, trig_cfgs[idx].slot, nx, ny);
			} else {
				ic->pressed = false;
				trig_touch_emit(1u /* UP */, trig_cfgs[idx].slot, ic->last_x, ic->last_y);
			}
			read_diff = true;
		}
		ic->last_state = state;
	}
	if (read_diff) {
		if (trig_i2c_read(idx, NX789J_TRIG_REG_DIFF_CH0, &diff_raw) == 0) {
			ic->diff = nx789j_trig_decode_diff(diff_raw);
		} else {
			ic->i2c_err++;
		}
	}
}

static void
trig_poll_all(bool force_read, bool read_diff)
{
	for (uint32_t i = 0u; i < NX789J_TRIG_COUNT; i++) {
		trig_poll_ic(i, force_read, read_diff);
	}
}

static void
trig_service_aot(void)
{
	if (g_trig.aot_done_seq == g_trig.aot_req_seq) {
		return;
	}
	g_trig.aot_done_seq = g_trig.aot_req_seq;
	if (!g_trig.probed) {
		trig_probe_all();
	}
	for (uint32_t i = 0u; i < NX789J_TRIG_COUNT; i++) {
		if (g_trig.ic[i].ready) {
			(void)trig_aot_ic(i);
		}
	}
	g_trig.aot_count++;
}

static int
trig_format_stats(char *buf, uint32_t cap)
{
	bool any_ready = g_trig.ic[0].ready || g_trig.ic[1].ready;
	int mode_sum = g_trig.hw_active ? NX789J_TRIG_MODE_ACTIVE : NX789J_TRIG_MODE_SLEEP;

	return snprintf(buf, cap,
	    "ready=%d en=%d dark=%d mode=%d "
	    "sar0=0x%08x(ok=%d,st=%u,pr=%u,diff=%d,err=%u) "
	    "sar1=0x%08x(ok=%d,st=%u,pr=%u,diff=%d,err=%u) "
	    "map=%u,%u,%u,%u aot=%u",
	    any_ready ? 1 : 0,
	    g_trig.enable_req ? 1 : 0,
	    g_trig.dark_pause ? 1 : 0,
	    mode_sum,
	    g_trig.ic[0].chipid, g_trig.ic[0].ready ? 1 : 0,
	    g_trig.ic[0].last_state, g_trig.ic[0].press_count,
	    g_trig.ic[0].diff, g_trig.ic[0].i2c_err,
	    g_trig.ic[1].chipid, g_trig.ic[1].ready ? 1 : 0,
	    g_trig.ic[1].last_state, g_trig.ic[1].press_count,
	    g_trig.ic[1].diff, g_trig.ic[1].i2c_err,
	    g_trig.map_lx, g_trig.map_ly, g_trig.map_rx, g_trig.map_ry,
	    g_trig.aot_count);
}

#ifdef HAKIOS_TRIGGERS_HOST_TEST

void
nx789j_trig_host_reset(const struct nx789j_trig_host_ops *ops)
{
	g_host_ops = ops;
	trig_init_defaults();
}

int
nx789j_trig_host_probe(void)
{
	trig_probe_all();
	return (g_trig.ic[0].ready || g_trig.ic[1].ready) ? 0 : -1;
}

int
nx789j_trig_host_set_enable(int en)
{
	g_trig.enable_req = en ? 1 : 0;
	trig_sync_hw_mode();
	return 0;
}

int
nx789j_trig_host_set_map(const char *s)
{
	uint32_t lx, ly, rx, ry;

	if (!nx789j_trig_parse_map(s, &lx, &ly, &rx, &ry)) {
		return -1;
	}
	g_trig.map_lx = lx;
	g_trig.map_ly = ly;
	g_trig.map_rx = rx;
	g_trig.map_ry = ry;
	return 0;
}

int
nx789j_trig_host_aot(void)
{
	g_trig.aot_req_seq++;
	trig_service_aot();
	return 0;
}

void
nx789j_trig_host_poll_once(bool force_read, bool read_diff)
{
	if (g_trig.hw_active && !g_trig.dark_pause && !g_trig.leaving) {
		trig_poll_all(force_read, read_diff);
	}
}

void
nx789j_trig_host_panel_sleep(void)
{
	g_trig.dark_pause = true;
	trig_sync_hw_mode();
}

void
nx789j_trig_host_panel_wake(void)
{
	g_trig.dark_pause = false;
	trig_sync_hw_mode();
}

void
nx789j_trig_host_quiesce(void)
{
	g_trig.leaving = true;
	trig_release_all();
}

int
nx789j_trig_host_format_stats(char *buf, uint32_t cap)
{
	return trig_format_stats(buf, cap);
}

#else /* !HAKIOS_TRIGGERS_HOST_TEST */

static void
trig_wake_worker(void)
{
	thread_wakeup((event_t)&trig_wake_chan);
}

static void
trig_worker_thread(__unused void *arg, __unused wait_result_t wr)
{
	/* Probe once at boot after RPMh/TLMM settle, then park in Sleep mode. */
	trig_delay_ms(500u);
	lck_mtx_lock(&trig_lock);
	if (!g_trig.leaving) {
		trig_probe_all();
		trig_sync_hw_mode();
	}
	for (;;) {
		if (g_trig.leaving) {
			trig_release_all();
			lck_mtx_unlock(&trig_lock);
			break;
		}
		trig_service_aot();
		trig_sync_hw_mode();
		if (g_trig.hw_active) {
			bool force_rd = (g_trig.poll_ticks % TRIG_REFRESH_TICKS) == 0u;
			bool diff_rd = (g_trig.poll_ticks % TRIG_DIFF_TICKS) == 0u;

			g_trig.poll_ticks++;
			trig_poll_all(force_rd, diff_rd);
			lck_mtx_unlock(&trig_lock);
			trig_delay_ms(TRIG_POLL_MS);
			lck_mtx_lock(&trig_lock);
		} else {
			/* ZERO idle CPU wakeups when disabled or panel dark. */
			assert_wait((event_t)&trig_wake_chan, THREAD_UNINT);
			lck_mtx_unlock(&trig_lock);
			thread_block(THREAD_CONTINUE_NULL);
			lck_mtx_lock(&trig_lock);
		}
	}
}

static int
sysctl_nx789j_triggers_enable(__unused struct sysctl_oid *oidp, __unused void *arg1,
    __unused int arg2, struct sysctl_req *req)
{
	int val = 0;
	int err;

	lck_mtx_lock(&trig_lock);
	val = g_trig.enable_req;
	lck_mtx_unlock(&trig_lock);

	err = sysctl_handle_int(oidp, &val, 0, req);
	if (err != 0 || req->newptr == USER_ADDR_NULL) {
		return err;
	}
	if (kauth_cred_getuid(kauth_cred_get()) != 0) {
		return EPERM;
	}
	val = val ? 1 : 0;
	lck_mtx_lock(&trig_lock);
	g_trig.enable_req = val;
	lck_mtx_unlock(&trig_lock);
	trig_wake_worker();
	return 0;
}

static int
sysctl_nx789j_triggers_map(__unused struct sysctl_oid *oidp, __unused void *arg1,
    __unused int arg2, struct sysctl_req *req)
{
	char buf[64];
	int err;

	lck_mtx_lock(&trig_lock);
	(void)snprintf(buf, sizeof(buf), "%u,%u,%u,%u",
	    g_trig.map_lx, g_trig.map_ly, g_trig.map_rx, g_trig.map_ry);
	lck_mtx_unlock(&trig_lock);

	err = sysctl_handle_string(oidp, buf, sizeof(buf), req);
	if (err != 0 || req->newptr == USER_ADDR_NULL) {
		return err;
	}
	if (kauth_cred_getuid(kauth_cred_get()) != 0) {
		return EPERM;
	}
	uint32_t lx = 0u, ly = 0u, rx = 0u, ry = 0u;
	if (!nx789j_trig_parse_map(buf, &lx, &ly, &rx, &ry)) {
		return EINVAL;
	}
	lck_mtx_lock(&trig_lock);
	g_trig.map_lx = lx;
	g_trig.map_ly = ly;
	g_trig.map_rx = rx;
	g_trig.map_ry = ry;
	lck_mtx_unlock(&trig_lock);
	return 0;
}

static int
sysctl_nx789j_triggers_aot(__unused struct sysctl_oid *oidp, __unused void *arg1,
    __unused int arg2, struct sysctl_req *req)
{
	int val = 0;
	int err;

	err = sysctl_handle_int(oidp, &val, 0, req);
	if (err != 0 || req->newptr == USER_ADDR_NULL) {
		return err;
	}
	if (kauth_cred_getuid(kauth_cred_get()) != 0) {
		return EPERM;
	}
	if (val == 1) {
		lck_mtx_lock(&trig_lock);
		g_trig.aot_req_seq++;
		lck_mtx_unlock(&trig_lock);
		trig_wake_worker();
	}
	return 0;
}

static int
sysctl_nx789j_triggers_stats(__unused struct sysctl_oid *oidp, __unused void *arg1,
    __unused int arg2, struct sysctl_req *req)
{
	char buf[256];

	lck_mtx_lock(&trig_lock);
	(void)trig_format_stats(buf, (uint32_t)sizeof(buf));
	lck_mtx_unlock(&trig_lock);
	return sysctl_handle_string(oidp, buf, sizeof(buf), req);
}

SYSCTL_PROC(_hw, OID_AUTO, nx789j_triggers_enable,
    CTLTYPE_INT | CTLFLAG_RW | CTLFLAG_ANYBODY | CTLFLAG_LOCKED,
    0, 0, sysctl_nx789j_triggers_enable, "I",
    "NX789J AW96205 dual shoulder triggers enable (0=sleep, 1=520Hz active)");
SYSCTL_PROC(_hw, OID_AUTO, nx789j_triggers_map,
    CTLTYPE_STRING | CTLFLAG_RW | CTLFLAG_ANYBODY | CTLFLAG_LOCKED,
    0, 0, sysctl_nx789j_triggers_map, "A",
    "NX789J shoulder trigger touch coords lx,ly,rx,ry (portrait px)");
SYSCTL_PROC(_hw, OID_AUTO, nx789j_triggers_aot,
    CTLTYPE_INT | CTLFLAG_RW | CTLFLAG_ANYBODY | CTLFLAG_LOCKED,
    0, 0, sysctl_nx789j_triggers_aot, "I",
    "Write 1 to trigger AW96205 AOT baseline recalibration");
SYSCTL_PROC(_hw, OID_AUTO, nx789j_triggers_stats,
    CTLTYPE_STRING | CTLFLAG_RD | CTLFLAG_LOCKED,
    0, 0, sysctl_nx789j_triggers_stats, "A",
    "NX789J AW96205 dual shoulder triggers cached telemetry (zero I2C)");

void
nx789j_triggers_panel_sleep(void)
{
	lck_mtx_lock(&trig_lock);
	if (!g_trig.inited) {
		lck_mtx_unlock(&trig_lock);
		return;
	}
	g_trig.dark_pause = true;
	/* Release held virtual fingers immediately on screen off. */
	trig_release_all();
	lck_mtx_unlock(&trig_lock);
	trig_wake_worker();
}

void
nx789j_triggers_panel_wake(void)
{
	lck_mtx_lock(&trig_lock);
	if (!g_trig.inited) {
		lck_mtx_unlock(&trig_lock);
		return;
	}
	g_trig.dark_pause = false;
	lck_mtx_unlock(&trig_lock);
	trig_wake_worker();
}

void
nx789j_triggers_quiesce(void)
{
	g_trig.leaving = true;
	/* Interrupt/panic safe: do not block on trig_lock. */
	for (uint32_t i = 0u; i < NX789J_TRIG_COUNT; i++) {
		if (g_trig.ic[i].ready) {
			(void)trig_i2c_write(i, NX789J_TRIG_REG_CMD,
			    (uint32_t)NX789J_TRIG_MODE_SLEEP);
		}
	}
}

void
nx789j_triggers_init(void)
{
	thread_t th = THREAD_NULL;

	lck_mtx_lock(&trig_lock);
	if (!g_trig.inited) {
		trig_init_defaults();
	}
	if (!trig_thread_started) {
		trig_thread_started = true;
		lck_mtx_unlock(&trig_lock);
		if (kernel_thread_start(trig_worker_thread, NULL, &th) == KERN_SUCCESS) {
			thread_deallocate(th);
		}
		return;
	}
	lck_mtx_unlock(&trig_lock);
}

#endif /* !HAKIOS_TRIGGERS_HOST_TEST */
