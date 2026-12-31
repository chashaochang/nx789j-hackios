/*
 * nx789j_triggers.h -- NX789J (RedMagic 10 Pro, SM8750) Dual 520 Hz Touch
 * Shoulder Triggers driver interface for Awinic AW96205 (chip ID 0x20226205).
 *
 * Verified directly from NX789J Android _b DT, aw9620x.ko disassembly, live
 * sysfs chip_info/reg dumps, and SM8750 sm8750.dtsi:
 *   - Shared rail : ldob9 (pm_humu_l9, 3.0 V via RPMh)
 *   - sar0 (L)    : 0x13 on qupv3_hub_i2c8 (0x9a0000), GPIO 206 SDA / 207 SCL,
 *                   IRQ GPIO 171 (0xab), channel_use_flag = 1
 *   - sar1 (R)    : 0x12 on qup2_se7 / i2c15 (0x89c000), GPIO 28 SDA / 29 SCL,
 *                   IRQ GPIO 182 (0xb6), channel_use_flag = 1
 *   - Wire format : 16-bit Big-Endian register addr + 32-bit Big-Endian value
 *   - Firmware    : factory MCU FW 0x00010008 resident in flash; NEVER reflashed
 */
#ifndef _SYS_NX789J_TRIGGERS_H_
#define _SYS_NX789J_TRIGGERS_H_

#include <stdbool.h>
#include <stdint.h>

#define NX789J_TRIG_CHIPID_AW96205      0x20226205u

#define NX789J_TRIG_SAR0_ADDR           0x13u
#define NX789J_TRIG_SAR1_ADDR           0x12u

#define NX789J_TRIG_REG_AOT_CAL         0x1A00u /* bits [15:8] = 0xFF00 triggers AOT */
#define NX789J_TRIG_REG_STAT0           0x1A18u /* ch0 bit0=raw, bit8=secondary */
#define NX789J_TRIG_REG_DIFF_CH0        0x1A84u /* signed fixed-point (/ 1024) */
#define NX789J_TRIG_REG_CMD             0x4408u /* 1=Active, 2=Sleep, 3=DeepSleep */
#define NX789J_TRIG_REG_HOSTIRQSRC      0x4410u /* read clears/returns IRQ flags */
#define NX789J_TRIG_REG_HOSTIRQEN       0x4414u /* default 0x00000006 */
#define NX789J_TRIG_REG_CHIPID          0xFF00u /* reads 0x20226205 */
#define NX789J_TRIG_REG_WAKE            0xFF10u /* write 1 wakes from DeepSleep */

#define NX789J_TRIG_AOT_MASK            0xFF00u
#define NX789J_TRIG_HOSTIRQEN_DEFAULT   0x00000006u

#define NX789J_TRIG_MODE_ACTIVE         1
#define NX789J_TRIG_MODE_SLEEP          2
#define NX789J_TRIG_MODE_DEEPSLEEP      3

/* Framebuffer portrait coordinates (1216 x 2688).
 * In standard landscape (triggers on top edge), top-left & top-right map to: */
#define NX789J_TRIG_FB_W                1216u
#define NX789J_TRIG_FB_H                2688u
#define NX789J_TRIG_DEFAULT_LX          260u
#define NX789J_TRIG_DEFAULT_LY          520u
#define NX789J_TRIG_DEFAULT_RX          260u
#define NX789J_TRIG_DEFAULT_RY          2168u

/* Dedicated virtual touch slots (distinct from real 0..9 finger IDs). */
#define NX789J_TRIG_SLOT_LEFT           10u
#define NX789J_TRIG_SLOT_RIGHT          11u

#define NX789J_TRIG_COUNT               2u

bool     nx789j_trig_reg_write_allowed(uint16_t reg);
void     nx789j_trig_pack_write(uint8_t addr7, uint16_t reg, uint32_t val, uint8_t out[7]);
uint32_t nx789j_trig_unpack_be32(const uint8_t in[4]);
uint32_t nx789j_trig_decode_stat0(uint32_t stat0);
bool     nx789j_trig_stat_is_pressed(uint32_t state);
int32_t  nx789j_trig_decode_diff(uint32_t raw);
bool     nx789j_trig_parse_map(const char *s, uint32_t *lx, uint32_t *ly, uint32_t *rx, uint32_t *ry);

#ifdef HAKIOS_TRIGGERS_HOST_TEST
#define NX789J_TRIG_TOUCH_DOWN          0u
#define NX789J_TRIG_TOUCH_UP            1u

struct nx789j_trig_touch_ev {
	uint32_t type;
	uint32_t slot;
	uint32_t x;
	uint32_t y;
};

struct nx789j_trig_host_ops {
	int  (*i2c_read)(uint32_t idx, uint8_t addr7, uint16_t reg, uint32_t *val);
	int  (*i2c_write)(uint32_t idx, uint8_t addr7, uint16_t reg, uint32_t val);
	bool (*irq_asserted)(uint32_t idx);
	void (*delay_ms)(uint32_t ms);
	void (*touch_emit)(uint32_t type, uint32_t slot, uint32_t x, uint32_t y);
	int  (*reg_vote_ldob9)(bool enable);
};

void nx789j_trig_host_reset(const struct nx789j_trig_host_ops *ops);
int  nx789j_trig_host_probe(void);
int  nx789j_trig_host_set_enable(int en);
int  nx789j_trig_host_set_map(const char *s);
int  nx789j_trig_host_aot(void);
void nx789j_trig_host_poll_once(bool force_read, bool read_diff);
void nx789j_trig_host_panel_sleep(void);
void nx789j_trig_host_panel_wake(void);
void nx789j_trig_host_quiesce(void);
int  nx789j_trig_host_format_stats(char *buf, uint32_t cap);
#else
void nx789j_triggers_init(void);
void nx789j_triggers_panel_sleep(void);
void nx789j_triggers_panel_wake(void);
void nx789j_triggers_quiesce(void);
#endif

#endif /* _SYS_NX789J_TRIGGERS_H_ */
