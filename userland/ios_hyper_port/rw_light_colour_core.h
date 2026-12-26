/*
 * SPDX-License-Identifier: BSD-2-Clause-Patent
 *
 * True Tone ambient light chromaticity (Kelvin -> CIE 1931 xy -> CIE XYZ) and
 * CoreBrightness ALS IOHIDEvent field constants for NX789J iOS 26.6.2.
 *
 * Adapted from melvincarroz/ios-hyper userland/userland/src/light_colour.h
 * (Kim et al. 2002 Planckian locus cubic fit).
 */
#ifndef RW_LIGHT_COLOUR_CORE_H
#define RW_LIGHT_COLOUR_CORE_H

#include <stdint.h>

#define RW_LIGHT_KELVIN_MIN     1700
#define RW_LIGHT_KELVIN_MAX     20000
#define RW_LIGHT_KELVIN_DAY     6504
#define RW_LIGHT_LUX_FOR_COLOUR 2000  /* millilux (2.0 lux) */

#define RW_HID_ALS_LEVEL         0xc0000u
#define RW_HID_ALS_COLOR_SPACE   0xc0006u  /* 1 = CIE XYZ */
#define RW_HID_ALS_TRISTIMULUS_X 0xc0007u
#define RW_HID_ALS_TRISTIMULUS_Y 0xc0008u
#define RW_HID_ALS_TRISTIMULUS_Z 0xc0009u
#define RW_HID_ALS_COLOR_TEMP    0xc000au  /* Kelvin */
#define RW_HID_ALS_ILLUMINANCE   0xc000bu  /* lux (double) */
#define RW_HID_ALS_TYPE_COLOUR   9

static inline void
rw_light_chromaticity(double kelvin, double *x, double *y)
{
	double t;
	double a;

	if (kelvin < (double)RW_LIGHT_KELVIN_MIN) {
		kelvin = (double)RW_LIGHT_KELVIN_MIN;
	} else if (kelvin > (double)RW_LIGHT_KELVIN_MAX) {
		kelvin = (double)RW_LIGHT_KELVIN_MAX;
	}
	t = 1000.0 / kelvin;
	if (kelvin < 4000.0) {
		a = ((-0.2661239 * t - 0.2343589) * t + 0.8776956) * t + 0.179910;
	} else {
		a = ((-3.0258469 * t + 2.1070379) * t + 0.2226347) * t + 0.240390;
	}
	*x = a;
	if (kelvin < 2222.0) {
		*y = ((-1.1063814 * a - 1.34811020) * a + 2.18555832) * a - 0.20219683;
	} else if (kelvin < 4000.0) {
		*y = ((-0.9549476 * a - 1.37418593) * a + 2.09137015) * a - 0.16748867;
	} else {
		*y = ((3.0817580 * a - 5.87338670) * a + 3.75112997) * a - 0.37001483;
	}
}

static inline int
rw_light_kelvin(long long millilux, long long millikelvin, int last_kelvin)
{
	long long kelvin = millikelvin / 1000LL;

	if (millilux < RW_LIGHT_LUX_FOR_COLOUR ||
	    kelvin < RW_LIGHT_KELVIN_MIN || kelvin > RW_LIGHT_KELVIN_MAX) {
		return (last_kelvin >= RW_LIGHT_KELVIN_MIN && last_kelvin <= RW_LIGHT_KELVIN_MAX)
		    ? last_kelvin
		    : RW_LIGHT_KELVIN_DAY;
	}
	return (int)kelvin;
}

static inline void
rw_light_xyz(double lux, int kelvin, double xyz[3])
{
	double x = 0.0;
	double y = 0.0;
	double big = (lux > 0.1) ? lux : 0.1;

	rw_light_chromaticity((double)kelvin, &x, &y);
	xyz[0] = big * x / y;
	xyz[1] = big;
	xyz[2] = big * (1.0 - x - y) / y;
}

#endif /* RW_LIGHT_COLOUR_CORE_H */
