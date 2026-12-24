/*
 * nx789j_rgb.h -- NX789J (RedMagic 10 Pro, SM8750) chassis RGB LED (Awinic AW22127 @ 0x6a).
 */
#ifndef _SYS_NX789J_RGB_H_
#define _SYS_NX789J_RGB_H_

#include <stdbool.h>
#include <stdint.h>

enum {
	NX789J_RGB_MODE_OFF     = 0,
	NX789J_RGB_MODE_SOLID   = 1,
	NX789J_RGB_MODE_BREATHE = 2,
	NX789J_RGB_MODE_RAINBOW = 3,
	NX789J_RGB_MODE_GAMING  = 4,
	NX789J_RGB_MODE_CYBER   = 5,
	NX789J_RGB_MODE_MAX     = 5,
};

#define NX789J_RGB_ZONE_TRIGGERS 0x1u
#define NX789J_RGB_ZONE_FAN      0x2u
#define NX789J_RGB_ZONE_LOGO     0x4u
#define NX789J_RGB_ZONE_ALL      0x7u

#define NX789J_RGB_IMAX_DEFAULT  9u     /* AW22XXX_IMAX_40mA -> reg 0x0B = 0x0E */
#define NX789J_RGB_IMAX_MAX      12u    /* AW22XXX_IMAX_75mA -> reg 0x0B = 0x07 */

#define NX789J_RGB_DEFAULT_COLOR  0xF00020u
#define NX789J_RGB_DEFAULT_BRIGHT 200u

#ifdef KERNEL
void nx789j_rgb_init(void);
void nx789j_rgb_quiesce(void);
void nx789j_rgb_panel_sleep(void);
void nx789j_rgb_panel_wake(void);

extern bool redwood_i2c3_read_reg8(uint8_t addr7, uint8_t reg, uint8_t *val);
extern bool redwood_i2c3_write_reg8(uint8_t addr7, uint8_t reg, uint8_t val);
extern int redwood_i2c3_last_err(void);
extern void redwood_i2c3_pin_snapshot(uint32_t *c70, uint32_t *i70, uint32_t *c71, uint32_t *i71);
#endif

#endif /* _SYS_NX789J_RGB_H_ */
