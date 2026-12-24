/*
 * nx789j_rgb.c -- NX789J (RedMagic 10 Pro, SM8750) chassis RGB LED driver
 * for Awinic AW22127 (chip ID 0x27, rev 0x76) on qupv3_hub_i2c3 (0x98c000 @ 0x6a).
 *
 * Verified directly from NX789J Android _b DT, zte_led.ko disassembly, stock
 * firmware blobs (fan_led_on.bin, aw_cfg0_1.bin, aw_cfg1_1.bin, m_led_off.bin,
 * touch_led_off.bin), and live sysfs register diffs:
 *   - Bus        : qupv3_hub_i2c3 (GPIO 70 SDA / GPIO 71 SCL), shared with AW88261
 *                  speakers via redwood_i2c3_{read,write}_reg8() mutex.
 *   - Reset      : TLMM GPIO 173 (0xad, active high, pull-up, 6 mA).
 *   - IRQ        : TLMM GPIO 174 (0xae, input, unused).
 *   - Regulators : none required in DT.
 *   - Flash ROM  : factory aw22xxx_fw.bin is permanently resident in AW22127 NVM.
 *
 * HARD SAFETY REDLINES:
 *   1. NEVER read or write TLMM GPIO 7 (nubia_ver-gpio overlaps camera CAM_RESET4).
 *   2. NEVER write AW22127 Flash ROM regs 0x20..0x24 or 0x30..0x39 (strict write whitelist).
 *   3. Default OFF (standby) at boot; zero periodic timers / zero idle CPU wakeups.
 *   4. Auto-pauses to standby on screen off; restores automatically on screen wake.
 *   5. Interrupt-safe nx789j_rgb_quiesce() drives GPIO 173 low on shutdown/reboot/panic.
 *   6. Pure integer arithmetic only (FP_ARITH=0, 0 ___udivti3).
 */
#ifndef HAKIOS_RGB_HOST_TEST
#include <kern/clock.h>
#include <kern/locks.h>
#include <kern/sched_prim.h>
#include <kern/thread.h>
#include <libkern/libkern.h>
#include <mach/mach_types.h>
#include <machine/machine_routines.h>
#include <pexpert/pexpert.h>
#include <sys/errno.h>
#include <sys/kauth.h>
#include <sys/nx789j_rgb.h>
#include <sys/proc.h>
#include <sys/sysctl.h>
#include <sys/systm.h>
#else
#include <stdarg.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include "nx789j_rgb.h"
#endif

#define AW22_I2C_ADDR           0x6au
#define AW22_REG_ID             0x00u
#define AW22_REG_SRST           0x01u
#define AW22_REG_GCR            0x02u
#define AW22_REG_MCTR           0x04u
#define AW22_REG_TASK0          0x05u
#define AW22_REG_TASK1          0x06u
#define AW22_REG_IER            0x09u
#define AW22_REG_IMAX           0x0bu
#define AW22_REG_AUDCTR         0x0cu
#define AW22_REG_PAGE           0xffu

#define AW22_CHIPID_AW22127     0x27u
#define AW22_REV_EXPECTED       0x76u
#define AW22_SRST_MAGIC         0x55u

#define TLMM_PHYS               0x0f100000UL
#define TLMM_SIZE_SM8750        0x102000UL
#define AW22_GPIO_RESET         173u
#define CFG_PULL_UP             3u
#define CFG_DRIVE_6MA           (2u << 6)       /* (((val >> 6) & 7) + 1) * 2 == 6 mA */
#define CFG_OUTPUT              (1u << 9)

#define AW22_MAX_RETRIES        3u
#define AW22_MAX_PKT_BYTES      256u

static const uint8_t aw22_imax_code[13] = {
	0x08u, 0x00u, 0x09u, 0x01u, 0x02u, 0x0bu, 0x03u, 0x0cu,
	0x04u, 0x0eu, 0x05u, 0x06u, 0x07u,
};

struct rgb_zone_spec {
	uint8_t start_cmd;
	uint8_t zone_id;
	uint8_t commit_cmd;
	uint8_t n_leds;
};

static const struct rgb_zone_spec aw22_zones[3] = {
	{ 0x01u, 0x00u, 0x80u, 2u },    /* Zone 0: Shoulder triggers (2 LEDs) */
	{ 0x41u, 0x01u, 0x81u, 4u },    /* Zone 1: Cooling fan ring (4 LEDs) */
	{ 0x51u, 0x02u, 0x82u, 2u },    /* Zone 2: Rear logo (2 LEDs) */
};

static const uint32_t aw22_rainbow_palette[4] = {
	0xF00020u,      /* Red */
	0xFF6000u,      /* Amber */
	0x06EB00u,      /* Green */
	0x0054FFu,      /* Blue */
};

static const uint32_t aw22_gaming_fan_palette[4] = {
	0xF00020u,
	0xFF4000u,
	0x06EB00u,
	0x0054FFu,
};

static inline bool
rgb_reg_write_allowed(uint8_t reg)
{
	switch (reg) {
	case AW22_REG_SRST:
	case AW22_REG_GCR:
	case AW22_REG_MCTR:
	case AW22_REG_TASK0:
	case AW22_REG_TASK1:
	case AW22_REG_IER:
	case AW22_REG_IMAX:
	case AW22_REG_AUDCTR:
	case AW22_REG_PAGE:
		return true;
	default:
		/* Rejects Flash ROM regs 0x20..0x24, 0x30..0x39, and all unknown regs. */
		return false;
	}
}

static inline uint8_t
rgb_scale_ch(uint8_t ch, uint32_t bright)
{
	uint32_t b = (bright > 255u) ? 255u : bright;
	uint32_t v = ((uint32_t)ch * b + 127u) / 255u;

	return (uint8_t)((v > 255u) ? 255u : v);
}

static inline uint32_t
rgb_scale_color(uint32_t color, uint32_t bright)
{
	uint8_t r = rgb_scale_ch((uint8_t)((color >> 16) & 0xffu), bright);
	uint8_t g = rgb_scale_ch((uint8_t)((color >> 8) & 0xffu), bright);
	uint8_t b = rgb_scale_ch((uint8_t)(color & 0xffu), bright);

	return ((uint32_t)r << 16) | ((uint32_t)g << 8) | (uint32_t)b;
}

static inline uint8_t
rgb_imax_to_reg(uint32_t imax_idx)
{
	if (imax_idx > NX789J_RGB_IMAX_MAX) {
		imax_idx = NX789J_RGB_IMAX_DEFAULT;
	}
	return aw22_imax_code[imax_idx];
}

/* ---- Shared State ------------------------------------------------------------------------------- */

struct nx789j_rgb_state {
	bool     ready;
	bool     broken;
	bool     active;
	bool     dark_pause;
	bool     reset_high;
	bool     leaving;
	uint8_t  chip_id;
	uint8_t  chip_rev;
	uint8_t  r02;
	uint8_t  r04;
	uint8_t  r0b;
	int      mode;
	int      color;
	int      bright;
	int      zones;
	int      imax;
	uint32_t applies;
	uint32_t errs;
	uint32_t resets;
	uint32_t applied_seq;
	uint32_t req_seq;
	uint32_t g173_cfg_orig;
	uint32_t g173_cfg_last;
	int      last_i2c_err;
};

static struct nx789j_rgb_state g_rgb = {
	.mode   = NX789J_RGB_MODE_OFF,
	.color  = (int)NX789J_RGB_DEFAULT_COLOR,
	.bright = (int)NX789J_RGB_DEFAULT_BRIGHT,
	.zones  = (int)NX789J_RGB_ZONE_ALL,
	.imax   = (int)NX789J_RGB_IMAX_DEFAULT,
};

#ifndef HAKIOS_RGB_HOST_TEST
extern vm_offset_t ml_io_map(vm_offset_t phys_addr, vm_size_t size);
extern kern_return_t thread_terminate(thread_t thread);
extern void loader_log_line(const char *line);
extern bool hakios_soc_is_sm8750(void);
extern bool hakios_dada_panel_is_off(void) __attribute__((weak));

static LCK_GRP_DECLARE(rgb_lck_grp, "nx789j_rgb");
static LCK_MTX_DECLARE(rgb_lock, &rgb_lck_grp);
static int rgb_wait_chan;
static vm_offset_t g_tlmm;
static bool g_inited;

static int
rgb_say(const char *fmt, ...) __printflike(1, 2);

static int
rgb_say(const char *fmt, ...)
{
	char line[256];
	va_list ap;
	int n;

	va_start(ap, fmt);
	n = vsnprintf(line, sizeof(line), fmt, ap);
	va_end(ap);
	loader_log_line(line);
	return n;
}

static inline uint32_t
tlmm_rd(uint32_t off)
{
	return *(volatile uint32_t *)(g_tlmm + off);
}

static inline void
tlmm_wr(uint32_t off, uint32_t val)
{
	*(volatile uint32_t *)(g_tlmm + off) = val;
	__builtin_arm_dsb(0xf);
}

static void
rgb_set_reset_pin(bool high)
{
	uint32_t base = 0x1000u * AW22_GPIO_RESET;
	uint32_t now, cfg;

	if (g_tlmm == 0) {
		return;
	}
	now = tlmm_rd(base);
	cfg = CFG_PULL_UP | CFG_DRIVE_6MA | CFG_OUTPUT;
	if ((now & (1u << 11)) != 0u) {
		/* SM8750 eGPIO pad: preserve bit 11 (present) and set bit 12 (APPS ownership). */
		cfg |= (1u << 11) | (1u << 12);
	}
	tlmm_wr(base + 4u, high ? 2u : 0u);
	tlmm_wr(base, cfg);
	g_rgb.g173_cfg_last = tlmm_rd(base);
	g_rgb.reset_high = high;
}

static uint32_t
rgb_get_reset_pin(void)
{
	uint32_t base = 0x1000u * AW22_GPIO_RESET;

	if (g_tlmm == 0) {
		return 0u;
	}
	return tlmm_rd(base + 4u) & 1u;
}

static void
rgb_wait_us(uint32_t us)
{
	if (g_rgb.leaving) {
		uint64_t until;

		nanoseconds_to_absolutetime((uint64_t)us * NSEC_PER_USEC, &until);
		until += mach_absolute_time();
		while (mach_absolute_time() < until) {
		}
		return;
	}
	delay_for_interval(us, NSEC_PER_USEC);
}

static bool
rgb_raw_read(uint8_t reg, uint8_t *val)
{
	return redwood_i2c3_read_reg8(AW22_I2C_ADDR, reg, val);
}

static bool
rgb_raw_write(uint8_t reg, uint8_t val)
{
	return redwood_i2c3_write_reg8(AW22_I2C_ADDR, reg, val);
}

static int
rgb_i2c_last_err(void)
{
	return redwood_i2c3_last_err();
}
#else
extern bool host_rgb_i2c_read(uint8_t addr7, uint8_t reg, uint8_t *val);
extern bool host_rgb_i2c_write(uint8_t addr7, uint8_t reg, uint8_t val);
extern void host_rgb_set_reset(uint32_t gpio, bool high);
extern uint32_t host_rgb_get_reset(uint32_t gpio);
extern void host_rgb_wait_us(uint32_t us);
extern void host_rgb_log(const char *line);

static int
rgb_say(const char *fmt, ...)
{
	char line[256];
	va_list ap;
	int n;

	va_start(ap, fmt);
	n = vsnprintf(line, sizeof(line), fmt, ap);
	va_end(ap);
	host_rgb_log(line);
	return n;
}

static void
rgb_set_reset_pin(bool high)
{
	host_rgb_set_reset(AW22_GPIO_RESET, high);
	g_rgb.reset_high = high;
}

static void
rgb_wait_us(uint32_t us)
{
	host_rgb_wait_us(us);
}

static bool
rgb_raw_read(uint8_t reg, uint8_t *val)
{
	return host_rgb_i2c_read(AW22_I2C_ADDR, reg, val);
}

static bool
rgb_raw_write(uint8_t reg, uint8_t val)
{
	return host_rgb_i2c_write(AW22_I2C_ADDR, reg, val);
}

static int
rgb_i2c_last_err(void)
{
	return 0;
}
#endif /* !HAKIOS_RGB_HOST_TEST */

/* ---- Verified Register I/O Helpers -------------------------------------------------------------- */

static bool
rgb_reg_write(uint8_t reg, uint8_t val)
{
	if (!rgb_reg_write_allowed(reg)) {
		rgb_say("rgb: BLOCKED write to non-whitelisted reg 0x%02x\n", reg);
		return false;
	}
	for (unsigned attempt = 0; attempt < AW22_MAX_RETRIES; attempt++) {
		if (rgb_raw_write(reg, val)) {
			return true;
		}
		if (attempt + 1u < AW22_MAX_RETRIES) {
			rgb_wait_us(1000u);
		}
	}
	g_rgb.last_i2c_err = rgb_i2c_last_err();
	return false;
}

static bool
rgb_reg_read(uint8_t reg, uint8_t *val)
{
	if (val == NULL) {
		return false;
	}
	for (unsigned attempt = 0; attempt < AW22_MAX_RETRIES; attempt++) {
		if (rgb_raw_read(reg, val)) {
			return true;
		}
		if (attempt + 1u < AW22_MAX_RETRIES) {
			rgb_wait_us(1000u);
		}
	}
	g_rgb.last_i2c_err = rgb_i2c_last_err();
	return false;
}

static bool
rgb_hw_reset_pulse(void)
{
	rgb_set_reset_pin(false);
	rgb_wait_us(2000u);
	rgb_set_reset_pin(true);
	rgb_wait_us(5000u);
	g_rgb.resets++;
	return true;
}

static bool
rgb_probe_chip(void)
{
	uint8_t rev = 0;
	uint8_t id = 0;
	bool ok_page, ok_srst;
	int err_page = 0, err_srst = 0;
#ifndef HAKIOS_RGB_HOST_TEST
	uint32_t g173_c0 = 0, g173_i0 = 0, g173_c1 = 0, g173_i1 = 0;
	uint32_t c70 = 0, i70 = 0, c71 = 0, i71 = 0;

	if (g_tlmm != 0) {
		uint32_t base = 0x1000u * AW22_GPIO_RESET;

		g173_c0 = tlmm_rd(base);
		g173_i0 = tlmm_rd(base + 4u);
		if (g_rgb.g173_cfg_orig == 0u) {
			g_rgb.g173_cfg_orig = g173_c0;
		}
	}
	redwood_i2c3_pin_snapshot(&c70, &i70, &c71, &i71);
#endif

	(void)rgb_hw_reset_pulse();
#ifndef HAKIOS_RGB_HOST_TEST
	if (g_tlmm != 0) {
		uint32_t base = 0x1000u * AW22_GPIO_RESET;

		g173_c1 = tlmm_rd(base);
		g173_i1 = tlmm_rd(base + 4u);
	}
	rgb_say("rgb: probe pins g173=%#x/%#x->%#x/%#x g70=%#x/%#x g71=%#x/%#x\n",
	    g173_c0, g173_i0, g173_c1, g173_i1, c70, i70, c71, i71);
#endif
	ok_page = rgb_reg_write(AW22_REG_PAGE, 0x00u);
	if (!ok_page) {
		err_page = rgb_i2c_last_err();
	}
	ok_srst = rgb_reg_write(AW22_REG_SRST, AW22_SRST_MAGIC);
	if (!ok_srst) {
		err_srst = rgb_i2c_last_err();
	}
	if (!ok_page || !ok_srst) {
		g_rgb.last_i2c_err = !ok_page ? err_page : err_srst;
		rgb_say("rgb: probe srst wr page=%u(e=%d) srst=%u(e=%d)\n",
		    ok_page ? 1u : 0u, err_page, ok_srst ? 1u : 0u, err_srst);
	}
	rgb_wait_us(3000u);
	if (!rgb_reg_read(AW22_REG_SRST, &rev)) {
		rgb_say("rgb: probe rev read failed (e=%d)\n", rgb_i2c_last_err());
		return false;
	}
	if (rev != AW22_REV_EXPECTED) {
		rgb_wait_us(1000u);
		if (!rgb_reg_read(AW22_REG_SRST, &rev) || rev != AW22_REV_EXPECTED) {
			rgb_say("rgb: unexpected rev=0x%02x (expected 0x%02x, e=%d)\n",
			    rev, AW22_REV_EXPECTED, rgb_i2c_last_err());
			return false;
		}
	}
	if (!rgb_reg_read(AW22_REG_ID, &id)) {
		rgb_say("rgb: probe chip id read failed (e=%d)\n", rgb_i2c_last_err());
		return false;
	}
	g_rgb.chip_rev = rev;
	g_rgb.chip_id = id;
	if (id != AW22_CHIPID_AW22127) {
		rgb_say("rgb: unknown chip id=0x%02x (expected 0x%02x)\n", id, AW22_CHIPID_AW22127);
		return false;
	}
	g_rgb.last_i2c_err = 0;
	return true;
}

static bool
rgb_enter_standby(void)
{
	bool ok;

	ok = rgb_reg_write(AW22_REG_PAGE, 0x00u) &&
	    rgb_reg_write(AW22_REG_TASK0, 0xffu) &&
	    rgb_reg_write(AW22_REG_MCTR, 0x01u) &&
	    rgb_reg_write(AW22_REG_GCR, 0x00u);
	rgb_wait_us(2500u);
	if (ok) {
		uint8_t r02 = 0, r04 = 0, r0b = 0;

		if (rgb_reg_read(AW22_REG_GCR, &r02)) {
			g_rgb.r02 = r02;
		}
		if (rgb_reg_read(AW22_REG_MCTR, &r04)) {
			g_rgb.r04 = r04;
		}
		if (rgb_reg_read(AW22_REG_IMAX, &r0b)) {
			g_rgb.r0b = r0b;
		}
		g_rgb.active = false;
	}
	return ok;
}

static bool
rgb_mcu_enable(uint32_t imax_idx)
{
	uint8_t gcr = 0;
	uint8_t imax_reg = rgb_imax_to_reg(imax_idx);

	if (!g_rgb.reset_high) {
		rgb_set_reset_pin(true);
		rgb_wait_us(2000u);
	}
	if (!rgb_reg_write(AW22_REG_PAGE, 0x00u) ||
	    !rgb_reg_read(AW22_REG_GCR, &gcr) ||
	    !rgb_reg_write(AW22_REG_GCR, (uint8_t)(gcr | 0x01u))) {
		return false;
	}
	rgb_wait_us(2500u);
	return rgb_reg_write(AW22_REG_GCR, 0x01u) &&
	    rgb_reg_write(AW22_REG_AUDCTR, 0x00u) &&
	    rgb_reg_write(AW22_REG_IMAX, imax_reg) &&
	    rgb_reg_write(AW22_REG_TASK0, 0x01u) &&
	    rgb_reg_write(AW22_REG_MCTR, 0x01u) &&
	    rgb_reg_write(AW22_REG_IER, 0x01u) &&
	    rgb_reg_write(AW22_REG_MCTR, 0x03u);
}

/* ---- Autonomous MCU Multi-Zone Packet Builder & Transmitter ------------------------------------- */

static bool
rgb_emit_stream(uint8_t start_cmd, uint8_t commit_cmd, const uint8_t *payload, uint32_t len)
{
	if (payload == NULL || len == 0u || len > AW22_MAX_PKT_BYTES) {
		return false;
	}
	if (!rgb_reg_write(AW22_REG_PAGE, 0x00u) ||
	    !rgb_reg_write(AW22_REG_AUDCTR, 0x00u) ||
	    !rgb_reg_write(AW22_REG_TASK0, start_cmd)) {
		return false;
	}
	for (uint32_t i = 0; i < len; i++) {
		if (!rgb_reg_write(AW22_REG_TASK1, payload[i]) ||
		    !rgb_reg_write(AW22_REG_MCTR, 0x07u)) {
			return false;
		}
	}
	return rgb_reg_write(AW22_REG_TASK0, commit_cmd);
}

static uint32_t
rgb_append_header(uint8_t *buf, const struct rgb_zone_spec *z)
{
	uint32_t p = 0;

	buf[p++] = z->zone_id;
	buf[p++] = z->commit_cmd;
	buf[p++] = 0x01u;
	buf[p++] = 0x01u;
	buf[p++] = 0x07u;
	buf[p++] = 0x00u;
	buf[p++] = 0x00u;
	buf[p++] = 0x01u;
	buf[p++] = z->n_leds;
	for (uint32_t i = 0; i < 12u; i++) {
		buf[p++] = 0x00u;
	}
	return p;
}

static uint32_t
rgb_append_descs(uint8_t *buf, uint32_t p, uint8_t n_leds, uint8_t n_steps)
{
	for (uint8_t i = 0; i < n_leds; i++) {
		buf[p++] = 0x01u;
		buf[p++] = 0x01u;
		buf[p++] = n_steps;
		for (uint32_t k = 0; k < 6u; k++) {
			buf[p++] = 0x00u;
		}
	}
	return p;
}

static uint32_t
rgb_append_step(uint8_t *buf, uint32_t p, uint8_t opcode, uint8_t start_pwm, uint8_t end_pwm, uint32_t color)
{
	buf[p++] = 0x01u;
	buf[p++] = opcode;
	buf[p++] = start_pwm;
	buf[p++] = end_pwm;
	buf[p++] = (uint8_t)((color >> 16) & 0xffu);
	buf[p++] = (uint8_t)((color >> 8) & 0xffu);
	buf[p++] = (uint8_t)(color & 0xffu);
	return p;
}

static uint32_t
rgb_build_zone_off(uint8_t zone_idx, uint8_t *buf)
{
	const struct rgb_zone_spec *z = &aw22_zones[zone_idx];
	uint8_t pwm = (zone_idx == 0u) ? 0x00u : 0xffu; /* matches touch_led_off.bin vs m_led_off.bin */
	uint32_t p = rgb_append_header(buf, z);

	p = rgb_append_descs(buf, p, z->n_leds, 1u);
	for (uint8_t i = 0; i < z->n_leds; i++) {
		buf[p++] = i;
		p = rgb_append_step(buf, p, 0xccu, pwm, pwm, 0x000000u);
	}
	return p;
}

static uint32_t
rgb_build_zone_solid(uint8_t zone_idx, uint32_t scaled_color, uint8_t *buf)
{
	const struct rgb_zone_spec *z = &aw22_zones[zone_idx];
	uint32_t p = rgb_append_header(buf, z);

	p = rgb_append_descs(buf, p, z->n_leds, 1u);
	for (uint8_t i = 0; i < z->n_leds; i++) {
		buf[p++] = i;
		p = rgb_append_step(buf, p, 0xccu, 0xffu, 0xffu, scaled_color);
	}
	return p;
}

static uint32_t
rgb_build_zone_breathe(uint8_t zone_idx, uint32_t scaled_color, uint8_t *buf)
{
	const struct rgb_zone_spec *z = &aw22_zones[zone_idx];
	uint32_t p = rgb_append_header(buf, z);

	p = rgb_append_descs(buf, p, z->n_leds, 4u);
	for (uint8_t i = 0; i < z->n_leds; i++) {
		buf[p++] = i;
		p = rgb_append_step(buf, p, 0xc2u, 0x00u, 0xffu, scaled_color);
		p = rgb_append_step(buf, p, 0xc2u, 0xffu, 0xffu, scaled_color);
		p = rgb_append_step(buf, p, 0xc2u, 0xffu, 0x00u, scaled_color);
		p = rgb_append_step(buf, p, 0xc2u, 0x00u, 0x00u, scaled_color);
	}
	return p;
}

static uint32_t
rgb_build_zone_rainbow(uint8_t zone_idx, uint32_t bright, uint8_t *buf)
{
	const struct rgb_zone_spec *z = &aw22_zones[zone_idx];
	uint32_t p = rgb_append_header(buf, z);

	p = rgb_append_descs(buf, p, z->n_leds, 4u);
	for (uint8_t i = 0; i < z->n_leds; i++) {
		buf[p++] = i;
		for (uint8_t s = 0; s < 4u; s++) {
			uint32_t c = rgb_scale_color(aw22_rainbow_palette[(i + s) & 3u], bright);
			p = rgb_append_step(buf, p, 0xc2u, 0xffu, 0xffu, c);
		}
	}
	return p;
}

static uint32_t
rgb_build_zone_packet(uint8_t zone_idx, int mode, uint32_t color, uint32_t bright, uint32_t zones_mask, uint8_t *buf)
{
	const struct rgb_zone_spec *z = &aw22_zones[zone_idx];
	uint32_t bit = 1u << zone_idx;

	if ((zones_mask & bit) == 0u || mode == NX789J_RGB_MODE_OFF || bright == 0u) {
		return rgb_build_zone_off(zone_idx, buf);
	}

	switch (mode) {
	case NX789J_RGB_MODE_SOLID:
		return rgb_build_zone_solid(zone_idx, rgb_scale_color(color, bright), buf);

	case NX789J_RGB_MODE_BREATHE:
		return rgb_build_zone_breathe(zone_idx, rgb_scale_color(color, bright), buf);

	case NX789J_RGB_MODE_RAINBOW:
		return rgb_build_zone_rainbow(zone_idx, bright, buf);

	case NX789J_RGB_MODE_GAMING:
		if (zone_idx == 1u) {
			/* Fan Ring: 4-color cyber ring solid */
			uint32_t p = rgb_append_header(buf, z);

			p = rgb_append_descs(buf, p, z->n_leds, 1u);
			for (uint8_t i = 0; i < z->n_leds; i++) {
				buf[p++] = i;
				p = rgb_append_step(buf, p, 0xccu, 0xffu, 0xffu,
				    rgb_scale_color(aw22_gaming_fan_palette[i & 3u], bright));
			}
			return p;
		}
		if (zone_idx == 2u) {
			/* Rear Logo: breathing RedMagic red */
			return rgb_build_zone_breathe(zone_idx, rgb_scale_color(0xF00020u, bright), buf);
		}
		/* Triggers: LED0 red, LED1 blue solid */
		{
			uint32_t p = rgb_append_header(buf, z);

			p = rgb_append_descs(buf, p, z->n_leds, 1u);
			buf[p++] = 0u;
			p = rgb_append_step(buf, p, 0xccu, 0xffu, 0xffu, rgb_scale_color(0xF00020u, bright));
			buf[p++] = 1u;
			p = rgb_append_step(buf, p, 0xccu, 0xffu, 0xffu, rgb_scale_color(0x0054FFu, bright));
			return p;
		}

	case NX789J_RGB_MODE_CYBER:
		if (zone_idx == 1u) {
			return rgb_build_zone_breathe(zone_idx, rgb_scale_color(0x00E5FFu, bright), buf);
		}
		if (zone_idx == 2u) {
			return rgb_build_zone_breathe(zone_idx, rgb_scale_color(0xFF00AAu, bright), buf);
		}
		{
			uint32_t p = rgb_append_header(buf, z);

			p = rgb_append_descs(buf, p, z->n_leds, 4u);
			for (uint8_t i = 0; i < z->n_leds; i++) {
				uint32_t c = rgb_scale_color(i == 0u ? 0x00E5FFu : 0xFF00AAu, bright);
				buf[p++] = i;
				p = rgb_append_step(buf, p, 0xc2u, 0x00u, 0xffu, c);
				p = rgb_append_step(buf, p, 0xc2u, 0xffu, 0xffu, c);
				p = rgb_append_step(buf, p, 0xc2u, 0xffu, 0x00u, c);
				p = rgb_append_step(buf, p, 0xc2u, 0x00u, 0x00u, c);
			}
			return p;
		}

	default:
		return rgb_build_zone_off(zone_idx, buf);
	}
}

static bool
rgb_apply_once(int mode, uint32_t color, uint32_t bright, uint32_t zones_mask, uint32_t imax_idx, bool dark_pause)
{
	uint8_t pkt[AW22_MAX_PKT_BYTES];
	uint8_t imax_reg = rgb_imax_to_reg(imax_idx);
	uint8_t r02 = 0, r04 = 0, r0b = 0;

	if (mode == NX789J_RGB_MODE_OFF || zones_mask == 0u || bright == 0u || dark_pause) {
		return rgb_enter_standby();
	}

	if (!rgb_mcu_enable(imax_idx)) {
		return false;
	}

	for (uint8_t zi = 0; zi < 3u; zi++) {
		uint32_t len = rgb_build_zone_packet(zi, mode, color, bright, zones_mask, pkt);

		if (!rgb_emit_stream(aw22_zones[zi].start_cmd, aw22_zones[zi].commit_cmd, pkt, len)) {
			return false;
		}
	}

	if (!rgb_reg_write(AW22_REG_PAGE, 0x00u) ||
	    !rgb_reg_write(AW22_REG_IMAX, imax_reg)) {
		return false;
	}
	if (rgb_reg_read(AW22_REG_GCR, &r02)) {
		g_rgb.r02 = r02;
	}
	if (rgb_reg_read(AW22_REG_MCTR, &r04)) {
		g_rgb.r04 = r04;
	}
	if (rgb_reg_read(AW22_REG_IMAX, &r0b)) {
		g_rgb.r0b = r0b;
	}
	g_rgb.active = true;
	return true;
}

static bool
rgb_apply_with_recovery(int mode, uint32_t color, uint32_t bright, uint32_t zones_mask, uint32_t imax_idx, bool dark_pause)
{
	if (rgb_apply_once(mode, color, bright, zones_mask, imax_idx, dark_pause)) {
		g_rgb.applies++;
		return true;
	}
	g_rgb.errs++;
	rgb_say("rgb: apply failed (mode=%d), attempting single HW reset recovery\n", mode);
	if (rgb_probe_chip() && rgb_apply_once(mode, color, bright, zones_mask, imax_idx, dark_pause)) {
		g_rgb.applies++;
		return true;
	}
	g_rgb.errs++;
	(void)rgb_enter_standby();
	rgb_set_reset_pin(false);
	g_rgb.active = false;
	g_rgb.broken = true;
	rgb_say("rgb: recovery failed, GPIO 173 forced low and driver latched broken\n");
	return false;
}

#ifndef HAKIOS_RGB_HOST_TEST
/* ---- Event-Driven Worker Thread (ZERO idle wakeups) --------------------------------------------- */

static void
rgb_worker_thread(void *arg, wait_result_t wr)
{
	(void)arg;
	(void)wr;

	g_tlmm = ml_io_map(TLMM_PHYS, TLMM_SIZE_SM8750);
	if (g_tlmm == 0) {
		rgb_say("rgb: TLMM map failed\n");
		g_rgb.broken = true;
		thread_terminate(current_thread());
		return;
	}

	if (!rgb_probe_chip()) {
		rgb_say("rgb: first probe failed (e=%d), retrying in 500 ms\n", g_rgb.last_i2c_err);
		rgb_wait_us(500000u);
		if (!rgb_probe_chip()) {
			rgb_set_reset_pin(false);
			g_rgb.broken = true;
			rgb_say("rgb: AW22127 probe failed on i2c3@0x%02x (GPIO70/71, rst=173, e=%d)\n",
			    AW22_I2C_ADDR, g_rgb.last_i2c_err);
			thread_terminate(current_thread());
			return;
		}
	}

	if (!rgb_reg_write(AW22_REG_PAGE, 0x00u) ||
	    !rgb_reg_write(AW22_REG_IMAX, rgb_imax_to_reg(NX789J_RGB_IMAX_DEFAULT)) ||
	    !rgb_enter_standby()) {
		g_rgb.errs++;
		rgb_set_reset_pin(false);
		g_rgb.broken = true;
		rgb_say("rgb: initial standby failed\n");
		thread_terminate(current_thread());
		return;
	}

	lck_mtx_lock(&rgb_lock);
	g_rgb.ready = true;
	if (hakios_dada_panel_is_off != NULL && hakios_dada_panel_is_off()) {
		g_rgb.dark_pause = true;
	}
	lck_mtx_unlock(&rgb_lock);
	rgb_say("rgb: AW22127 ready (chip=0x%02x rev=0x%02x i2c3@0x%02x rst=gpio%u standby)\n",
	    g_rgb.chip_id, g_rgb.chip_rev, AW22_I2C_ADDR, AW22_GPIO_RESET);

	for (;;) {
		int mode, color, bright, zones, imax;
		bool dark_pause, leaving, broken;
		uint32_t seq;

		lck_mtx_lock(&rgb_lock);
		while (g_rgb.applied_seq == g_rgb.req_seq && !g_rgb.leaving && !g_rgb.broken) {
			(void)msleep(&rgb_wait_chan, &rgb_lock, PZERO, "nx789j_rgb", NULL);
		}
		leaving = g_rgb.leaving;
		broken = g_rgb.broken;
		seq = g_rgb.req_seq;
		mode = g_rgb.mode;
		color = g_rgb.color;
		bright = g_rgb.bright;
		zones = g_rgb.zones;
		imax = g_rgb.imax;
		dark_pause = g_rgb.dark_pause;
		lck_mtx_unlock(&rgb_lock);

		if (leaving || broken) {
			break;
		}
		(void)rgb_apply_with_recovery(mode, (uint32_t)color, (uint32_t)bright,
		    (uint32_t)zones, (uint32_t)imax, dark_pause);

		lck_mtx_lock(&rgb_lock);
		g_rgb.applied_seq = seq;
		lck_mtx_unlock(&rgb_lock);
	}
	thread_terminate(current_thread());
}

/* ---- Sysctls (root or SpringBoard only, exact redwood_rm_fan.c pattern) ------------------------- */

static bool
rgb_write_caller_allowed(void)
{
	char pname[32] = "";

	if (suser(kauth_cred_get(), NULL) == 0) {
		return true;
	}
	proc_selfname(pname, sizeof(pname));
	return strcmp(pname, "SpringBoard") == 0;
}

static int
rgb_handle_int_sysctl(struct sysctl_oid *oidp, struct sysctl_req *req, int *field, int lo, int hi)
{
	int val;
	int err;

	lck_mtx_lock(&rgb_lock);
	val = *field;
	lck_mtx_unlock(&rgb_lock);

	err = sysctl_handle_int(oidp, &val, 0, req);
	if (err != 0 || req->newptr == USER_ADDR_NULL) {
		return err;
	}
	if (!rgb_write_caller_allowed()) {
		return EPERM;
	}
	if (val < lo || val > hi) {
		return EINVAL;
	}
	lck_mtx_lock(&rgb_lock);
	if (!g_rgb.ready) {
		lck_mtx_unlock(&rgb_lock);
		return ENXIO;
	}
	if (g_rgb.broken && field == &g_rgb.mode && val != NX789J_RGB_MODE_OFF) {
		lck_mtx_unlock(&rgb_lock);
		return EIO;
	}
	*field = val;
	g_rgb.req_seq++;
	thread_wakeup((event_t)&rgb_wait_chan);
	lck_mtx_unlock(&rgb_lock);
	return 0;
}

static int
sysctl_nx789j_rgb_mode(struct sysctl_oid *oidp, __unused void *arg1, __unused int arg2, struct sysctl_req *req)
{
	return rgb_handle_int_sysctl(oidp, req, &g_rgb.mode, NX789J_RGB_MODE_OFF, NX789J_RGB_MODE_MAX);
}

static int
sysctl_nx789j_rgb_color(struct sysctl_oid *oidp, __unused void *arg1, __unused int arg2, struct sysctl_req *req)
{
	return rgb_handle_int_sysctl(oidp, req, &g_rgb.color, 0, 0x00FFFFFF);
}

static int
sysctl_nx789j_rgb_brightness(struct sysctl_oid *oidp, __unused void *arg1, __unused int arg2, struct sysctl_req *req)
{
	return rgb_handle_int_sysctl(oidp, req, &g_rgb.bright, 0, 255);
}

static int
sysctl_nx789j_rgb_zones(struct sysctl_oid *oidp, __unused void *arg1, __unused int arg2, struct sysctl_req *req)
{
	return rgb_handle_int_sysctl(oidp, req, &g_rgb.zones, 0, (int)NX789J_RGB_ZONE_ALL);
}

static int
sysctl_nx789j_rgb_imax(struct sysctl_oid *oidp, __unused void *arg1, __unused int arg2, struct sysctl_req *req)
{
	return rgb_handle_int_sysctl(oidp, req, &g_rgb.imax, 0, (int)NX789J_RGB_IMAX_MAX);
}

static int
sysctl_nx789j_rgb_stats(__unused struct sysctl_oid *oidp, __unused void *arg1, __unused int arg2, struct sysctl_req *req)
{
	char buf[320];
	int n;
	size_t len;
	struct nx789j_rgb_state s;
	uint32_t g173, g173_cfg;

	lck_mtx_lock(&rgb_lock);
	s = g_rgb;
	lck_mtx_unlock(&rgb_lock);
	g173 = rgb_get_reset_pin();
	g173_cfg = (g_tlmm != 0) ? tlmm_rd(0x1000u * AW22_GPIO_RESET) : s.g173_cfg_last;

	n = snprintf(buf, sizeof(buf),
	    "ready=%u broken=%u chip=0x%02x rev=0x%02x active=%u dark_pause=%u "
	    "mode=%d color=0x%06x bright=%d zones=%d imax=%d "
	    "r02=0x%02x r04=0x%02x r0b=0x%02x g173=%u "
	    "applies=%u errs=%u resets=%u i2c_err=%d g173_cfg=0x%x",
	    s.ready ? 1u : 0u, s.broken ? 1u : 0u, s.chip_id, s.chip_rev,
	    s.active ? 1u : 0u, s.dark_pause ? 1u : 0u,
	    s.mode, (unsigned)s.color, s.bright, s.zones, s.imax,
	    s.r02, s.r04, s.r0b, g173,
	    s.applies, s.errs, s.resets, s.last_i2c_err, g173_cfg);
	len = (n < 0) ? 0u : ((size_t)n >= sizeof(buf) ? sizeof(buf) - 1u : (size_t)n);
	return SYSCTL_OUT(req, buf, len + 1u);
}

SYSCTL_PROC(_hw, OID_AUTO, nx789j_rgb_mode,
    CTLTYPE_INT | CTLFLAG_RW | CTLFLAG_ANYBODY | CTLFLAG_LOCKED,
    0, 0, sysctl_nx789j_rgb_mode, "I", "NX789J AW22127 RGB mode (0=off 1=solid 2=breathe 3=rainbow 4=gaming 5=cyber)");
SYSCTL_PROC(_hw, OID_AUTO, nx789j_rgb_color,
    CTLTYPE_INT | CTLFLAG_RW | CTLFLAG_ANYBODY | CTLFLAG_LOCKED,
    0, 0, sysctl_nx789j_rgb_color, "I", "NX789J AW22127 RGB 24-bit color (0xRRGGBB)");
SYSCTL_PROC(_hw, OID_AUTO, nx789j_rgb_brightness,
    CTLTYPE_INT | CTLFLAG_RW | CTLFLAG_ANYBODY | CTLFLAG_LOCKED,
    0, 0, sysctl_nx789j_rgb_brightness, "I", "NX789J AW22127 RGB brightness (0..255)");
SYSCTL_PROC(_hw, OID_AUTO, nx789j_rgb_zones,
    CTLTYPE_INT | CTLFLAG_RW | CTLFLAG_ANYBODY | CTLFLAG_LOCKED,
    0, 0, sysctl_nx789j_rgb_zones, "I", "NX789J AW22127 RGB zone mask (1=triggers 2=fan 4=logo 7=all)");
SYSCTL_PROC(_hw, OID_AUTO, nx789j_rgb_imax,
    CTLTYPE_INT | CTLFLAG_RW | CTLFLAG_ANYBODY | CTLFLAG_LOCKED,
    0, 0, sysctl_nx789j_rgb_imax, "I", "NX789J AW22127 RGB IMAX index (0..12, default 9=40mA)");
SYSCTL_PROC(_hw, OID_AUTO, nx789j_rgb_stats,
    CTLTYPE_STRING | CTLFLAG_RD | CTLFLAG_LOCKED,
    NULL, 0, sysctl_nx789j_rgb_stats, "A", "NX789J AW22127 RGB driver status (cached, zero I2C)");

/* ---- Lifecycle Hooks ---------------------------------------------------------------------------- */

void
nx789j_rgb_panel_sleep(void)
{
	bool wake_worker = false;

	if (!g_inited || g_rgb.leaving || !g_rgb.ready || g_rgb.broken) {
		return;
	}
	lck_mtx_lock(&rgb_lock);
	if (!g_rgb.dark_pause) {
		g_rgb.dark_pause = true;
		if (g_rgb.active || g_rgb.mode != NX789J_RGB_MODE_OFF) {
			g_rgb.req_seq++;
			wake_worker = true;
		}
	}
	lck_mtx_unlock(&rgb_lock);
	if (wake_worker) {
		thread_wakeup((event_t)&rgb_wait_chan);
	}
}

void
nx789j_rgb_panel_wake(void)
{
	bool wake_worker = false;

	if (!g_inited || g_rgb.leaving || !g_rgb.ready || g_rgb.broken) {
		return;
	}
	lck_mtx_lock(&rgb_lock);
	if (g_rgb.dark_pause) {
		g_rgb.dark_pause = false;
		if (g_rgb.mode != NX789J_RGB_MODE_OFF) {
			g_rgb.req_seq++;
			wake_worker = true;
		}
	}
	lck_mtx_unlock(&rgb_lock);
	if (wake_worker) {
		thread_wakeup((event_t)&rgb_wait_chan);
	}
}

void
nx789j_rgb_quiesce(void)
{
	g_rgb.leaving = true;
	g_rgb.active = false;
	if (g_tlmm != 0) {
		rgb_set_reset_pin(false);
	}
}

void
nx789j_rgb_init(void)
{
	int enabled = 1;
	thread_t th = THREAD_NULL;

	if (g_inited || !hakios_soc_is_sm8750()) {
		return;
	}
	if (PE_parse_boot_argn("rgb", &enabled, sizeof(enabled)) && enabled == 0) {
		rgb_say("rgb: disabled via boot-arg rgb=0\n");
		return;
	}
	g_inited = true;
	if (kernel_thread_start(rgb_worker_thread, NULL, &th) == KERN_SUCCESS) {
		thread_deallocate(th);
	} else {
		g_rgb.broken = true;
		rgb_say("rgb: kernel_thread_start failed\n");
	}
}
#else /* HAKIOS_RGB_HOST_TEST */
void rgb_test_reset_state(void);
bool rgb_test_probe(void);
bool rgb_test_apply(int mode, uint32_t color, uint32_t bright, uint32_t zones, uint32_t imax, bool dark_pause);
uint32_t rgb_test_build_packet(uint8_t zone_idx, int mode, uint32_t color, uint32_t bright, uint32_t zones, uint8_t *out);
bool rgb_test_write_reg(uint8_t reg, uint8_t val);
void rgb_test_quiesce(void);
bool rgb_test_is_ready(void);
bool rgb_test_is_active(void);
bool rgb_test_is_broken(void);
uint8_t rgb_test_imax_reg(uint32_t idx);
uint32_t rgb_test_errs(void);
uint32_t rgb_test_applies(void);
uint32_t rgb_test_resets(void);
bool rgb_test_reset_high(void);
uint8_t rgb_test_r02(void);
uint8_t rgb_test_r0b(void);

void
rgb_test_reset_state(void)
{
	memset(&g_rgb, 0, sizeof(g_rgb));
	g_rgb.mode = NX789J_RGB_MODE_OFF;
	g_rgb.color = (int)NX789J_RGB_DEFAULT_COLOR;
	g_rgb.bright = (int)NX789J_RGB_DEFAULT_BRIGHT;
	g_rgb.zones = (int)NX789J_RGB_ZONE_ALL;
	g_rgb.imax = (int)NX789J_RGB_IMAX_DEFAULT;
}

bool
rgb_test_probe(void)
{
	bool ok = rgb_probe_chip();
	if (ok) {
		ok = rgb_reg_write(AW22_REG_PAGE, 0x00u) &&
		    rgb_reg_write(AW22_REG_IMAX, rgb_imax_to_reg(NX789J_RGB_IMAX_DEFAULT)) &&
		    rgb_enter_standby();
	}
	g_rgb.ready = ok;
	g_rgb.broken = !ok;
	return ok;
}

bool
rgb_test_apply(int mode, uint32_t color, uint32_t bright, uint32_t zones, uint32_t imax, bool dark_pause)
{
	g_rgb.mode = mode;
	g_rgb.color = (int)color;
	g_rgb.bright = (int)bright;
	g_rgb.zones = (int)zones;
	g_rgb.imax = (int)imax;
	g_rgb.dark_pause = dark_pause;
	return rgb_apply_with_recovery(mode, color, bright, zones, imax, dark_pause);
}

uint32_t
rgb_test_build_packet(uint8_t zone_idx, int mode, uint32_t color, uint32_t bright, uint32_t zones, uint8_t *out)
{
	uint8_t payload[AW22_MAX_PKT_BYTES];
	uint32_t plen = rgb_build_zone_packet(zone_idx, mode, color, bright, zones, payload);
	uint32_t p = 0;

	out[p++] = AW22_REG_PAGE;
	out[p++] = 0x00u;
	out[p++] = AW22_REG_AUDCTR;
	out[p++] = 0x00u;
	out[p++] = AW22_REG_TASK0;
	out[p++] = aw22_zones[zone_idx].start_cmd;
	for (uint32_t i = 0; i < plen; i++) {
		out[p++] = AW22_REG_TASK1;
		out[p++] = payload[i];
		out[p++] = AW22_REG_MCTR;
		out[p++] = 0x07u;
	}
	out[p++] = AW22_REG_TASK0;
	out[p++] = aw22_zones[zone_idx].commit_cmd;
	return p;
}

bool rgb_test_write_reg(uint8_t reg, uint8_t val) { return rgb_reg_write(reg, val); }
void rgb_test_quiesce(void) { g_rgb.leaving = true; g_rgb.active = false; rgb_set_reset_pin(false); }
bool rgb_test_is_ready(void) { return g_rgb.ready; }
bool rgb_test_is_active(void) { return g_rgb.active; }
bool rgb_test_is_broken(void) { return g_rgb.broken; }
uint8_t rgb_test_imax_reg(uint32_t idx) { return rgb_imax_to_reg(idx); }
uint32_t rgb_test_errs(void) { return g_rgb.errs; }
uint32_t rgb_test_applies(void) { return g_rgb.applies; }
uint32_t rgb_test_resets(void) { return g_rgb.resets; }
bool rgb_test_reset_high(void) { return g_rgb.reset_high; }
uint8_t rgb_test_r02(void) { return g_rgb.r02; }
uint8_t rgb_test_r0b(void) { return g_rgb.r0b; }
#endif /* !HAKIOS_RGB_HOST_TEST */
