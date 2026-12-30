#!/usr/bin/env python3
"""
Host unit test suite for nx789j_rgb.c (AW22127 @ 0x6a on SM8750 qupv3_hub_i2c3).
Compiles nx789j_rgb.c with -DHAKIOS_RGB_HOST_TEST -Wall -Wextra -Werror
-fsanitize=address,leak,undefined and asserts:
  1. Probe succeeds only for rev=0x76 + chip=0x27 (rejects wrong ID / NACK).
  2. Strict write-register whitelist blocks Flash ROM regs (0x20..0x24, 0x30..0x39).
  3. Exact byte-for-byte MCU packet parity against stock Android _b firmware bins
     (aw_cfg0_1.bin, aw_cfg1_1.bin, fan_led_on.bin, m_led_off.bin, touch_led_off.bin).
  4. All 6 modes, zone masks, brightness scaling, IMAX lookup table, and recovery.
  5. Panel dark_pause sleep/wake transitions and interrupt-safe quiesce() (GPIO173=0).
  6. Hard redline: TLMM GPIO 7 is NEVER read or written (gpio7_ops == 0).
"""
import os
import subprocess
import sys
import tempfile
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
RGB_C = REPO / "patches/xnu-12377/added/bsd/dev/nx789j_rgb.c"
RGB_H_DIR = REPO / "patches/xnu-12377/added/bsd/sys"
DEFAULT_REF_DIR = REPO.parent / "hakios-work/p16-rgb/recon/fw"

HARNESS_C = r"""
#include <assert.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "nx789j_rgb.h"

extern void rgb_test_reset_state(void);
extern bool rgb_test_probe(void);
extern bool rgb_test_apply(int mode, uint32_t color, uint32_t bright, uint32_t zones, uint32_t imax, bool dark_pause);
extern uint32_t rgb_test_build_packet(uint8_t zone_idx, int mode, uint32_t color, uint32_t bright, uint32_t zones, uint8_t *out);
extern bool rgb_test_write_reg(uint8_t reg, uint8_t val);
extern void rgb_test_quiesce(void);
extern bool rgb_test_is_ready(void);
extern bool rgb_test_is_active(void);
extern bool rgb_test_is_broken(void);
extern uint8_t rgb_test_imax_reg(uint32_t idx);
extern uint32_t rgb_test_errs(void);
extern uint32_t rgb_test_applies(void);
extern uint32_t rgb_test_resets(void);
extern bool rgb_test_reset_high(void);
extern uint8_t rgb_test_r02(void);
extern uint8_t rgb_test_r0b(void);

static uint8_t fake_regs[256];
static uint32_t gpio_level[256];
static uint32_t gpio7_ops = 0;
static uint32_t write_calls = 0;
static int fail_writes_left = 0;
static bool hard_nack = false;

static void reset_hw(void) {
    memset(fake_regs, 0, sizeof(fake_regs));
    memset(gpio_level, 0, sizeof(gpio_level));
    fake_regs[0x00] = 0x27; /* AW22127 */
    fake_regs[0x01] = 0x76; /* expected rev */
    write_calls = 0;
    fail_writes_left = 0;
    hard_nack = false;
}

bool host_rgb_i2c_read(uint8_t addr7, uint8_t reg, uint8_t *val) {
    assert(addr7 == 0x6au);
    if (hard_nack) return false;
    *val = fake_regs[reg];
    return true;
}

bool host_rgb_i2c_write(uint8_t addr7, uint8_t reg, uint8_t val) {
    assert(addr7 == 0x6au);
    /* Never allow Flash ROM writes even to reach the bus. */
    assert(!(reg >= 0x20u && reg <= 0x24u));
    assert(!(reg >= 0x30u && reg <= 0x39u));
    write_calls++;
    if (hard_nack) return false;
    if (fail_writes_left > 0) {
        fail_writes_left--;
        return false;
    }
    if (reg == 0x01u && val == 0x55u) {
        fake_regs[0x01] = 0x76u;
    } else if (reg != 0x00u) {
        fake_regs[reg] = val;
    }
    return true;
}

void host_rgb_set_reset(uint32_t gpio, bool high) {
    if (gpio == 7u) gpio7_ops++;
    assert(gpio == 173u);
    gpio_level[gpio] = high ? 1u : 0u;
}

uint32_t host_rgb_get_reset(uint32_t gpio) {
    if (gpio == 7u) gpio7_ops++;
    assert(gpio == 173u);
    return gpio_level[gpio];
}

void host_rgb_wait_us(uint32_t us) { (void)us; }
void host_rgb_log(const char *line) { (void)line; }

static void assert_matches_ref(const char *ref_dir, const char *name, const uint8_t *buf, uint32_t len) {
    char path[512];
    int n = snprintf(path, sizeof(path), "%s/%s", ref_dir, name);
    assert(n > 0 && (size_t)n < sizeof(path));
    FILE *f = fopen(path, "rb");
    if (!f) {
        perror(path);
        exit(1);
    }
    uint8_t ref[1024];
    size_t rlen = fread(ref, 1, sizeof(ref), f);
    fclose(f);
    if (rlen != len || memcmp(ref, buf, len) != 0) {
        fprintf(stderr, "MISMATCH against %s: got %u B, ref %zu B\n", name, len, rlen);
        size_t lim = rlen < len ? rlen : len;
        for (size_t i = 0; i < lim; i++) {
            if (ref[i] != buf[i]) {
                fprintf(stderr, "  first diff at +%zu: got=0x%02x ref=0x%02x\n", i, buf[i], ref[i]);
                break;
            }
        }
        abort();
    }
    printf("  ref parity OK: %s (%u B)\n", name, len);
}

int main(int argc, char **argv) {
    const char *ref_dir = (argc > 1) ? argv[1] : "";
    uint8_t pkt[1024];
    uint32_t len;

    /* 1. Probe success & standby */
    reset_hw();
    rgb_test_reset_state();
    assert(rgb_test_probe());
    assert(rgb_test_is_ready() && !rgb_test_is_broken() && !rgb_test_is_active());
    assert(rgb_test_reset_high() && gpio_level[173] == 1u);
    assert(rgb_test_r02() == 0x00u);
    assert(rgb_test_r0b() == 0x0eu); /* 40 mA default */

    /* 2. Reject wrong chip ID & NACK */
    reset_hw();
    rgb_test_reset_state();
    fake_regs[0x00] = 0x18; /* AW22118, not AW22127 */
    assert(!rgb_test_probe());
    assert(!rgb_test_is_ready() && rgb_test_is_broken());

    reset_hw();
    rgb_test_reset_state();
    hard_nack = true;
    assert(!rgb_test_probe());
    assert(!rgb_test_is_ready() && rgb_test_is_broken());

    /* 3. Strict register whitelist rejects Flash ROM regs */
    reset_hw();
    rgb_test_reset_state();
    uint32_t before = write_calls;
    for (uint8_t r = 0x20u; r <= 0x24u; r++) assert(!rgb_test_write_reg(r, 0x00u));
    for (uint8_t r = 0x30u; r <= 0x39u; r++) assert(!rgb_test_write_reg(r, 0x00u));
    assert(!rgb_test_write_reg(0x00u, 0x00u));
    assert(!rgb_test_write_reg(0x07u, 0x00u));
    assert(write_calls == before);

    /* 4. IMAX lookup table matches stock zte_led.ko */
    static const uint8_t exp_imax[13] = {
        0x08, 0x00, 0x09, 0x01, 0x02, 0x0b, 0x03, 0x0c, 0x04, 0x0e, 0x05, 0x06, 0x07
    };
    for (uint32_t i = 0; i < 13u; i++) {
        assert(rgb_test_imax_reg(i) == exp_imax[i]);
    }
    assert(rgb_test_imax_reg(99u) == 0x0eu);

    /* 5. Exact byte-for-byte parity against stock Android _b firmware bins */
    if (ref_dir[0] != '\0') {
        len = rgb_test_build_packet(2u, NX789J_RGB_MODE_SOLID, 0xF00020u, 255u, NX789J_RGB_ZONE_ALL, pkt);
        assert(len == 228u);
        assert_matches_ref(ref_dir, "aw_cfg0_1.bin", pkt, len);

        len = rgb_test_build_packet(2u, NX789J_RGB_MODE_BREATHE, 0xF00020u, 255u, NX789J_RGB_ZONE_ALL, pkt);
        assert(len == 396u);
        assert_matches_ref(ref_dir, "aw_cfg1_1.bin", pkt, len);

        len = rgb_test_build_packet(1u, NX789J_RGB_MODE_GAMING, 0xF00020u, 255u, NX789J_RGB_ZONE_ALL, pkt);
        assert(len == 364u);
        assert_matches_ref(ref_dir, "fan_led_on.bin", pkt, len);

        len = rgb_test_build_packet(2u, NX789J_RGB_MODE_OFF, 0x000000u, 255u, NX789J_RGB_ZONE_ALL, pkt);
        assert(len == 228u);
        assert_matches_ref(ref_dir, "m_led_off.bin", pkt, len);

        len = rgb_test_build_packet(0u, NX789J_RGB_MODE_OFF, 0x000000u, 255u, NX789J_RGB_ZONE_ALL, pkt);
        assert(len == 228u);
        assert_matches_ref(ref_dir, "touch_led_off.bin", pkt, len);
    }

    /* 6. All 6 modes + zone masks + brightness + dark_pause + wake restore */
    reset_hw();
    rgb_test_reset_state();
    assert(rgb_test_probe());
    for (int m = NX789J_RGB_MODE_SOLID; m <= NX789J_RGB_MODE_CYBER; m++) {
        assert(rgb_test_apply(m, 0x00FFFFu, 180u, NX789J_RGB_ZONE_ALL, 9u, false));
        assert(rgb_test_is_active() && rgb_test_r02() == 0x01u && rgb_test_r0b() == 0x0eu);
    }
    /* Per-zone mask */
    assert(rgb_test_apply(NX789J_RGB_MODE_SOLID, 0xFF0000u, 200u, NX789J_RGB_ZONE_FAN, 7u, false));
    assert(rgb_test_is_active() && rgb_test_r0b() == 0x0cu);
    /* Screen-off auto-pause -> standby */
    assert(rgb_test_apply(NX789J_RGB_MODE_RAINBOW, 0xF00020u, 200u, NX789J_RGB_ZONE_ALL, 9u, true));
    assert(!rgb_test_is_active() && rgb_test_r02() == 0x00u);
    /* Screen wake -> auto restore */
    assert(rgb_test_apply(NX789J_RGB_MODE_RAINBOW, 0xF00020u, 200u, NX789J_RGB_ZONE_ALL, 9u, false));
    assert(rgb_test_is_active() && rgb_test_r02() == 0x01u);
    /* Explicit OFF -> standby */
    assert(rgb_test_apply(NX789J_RGB_MODE_OFF, 0xF00020u, 200u, NX789J_RGB_ZONE_ALL, 9u, false));
    assert(!rgb_test_is_active() && rgb_test_r02() == 0x00u);

    /* 7. Transient retry + hard fault recovery latch */
    fail_writes_left = 2; /* within AW22_MAX_RETRIES=3 */
    assert(rgb_test_apply(NX789J_RGB_MODE_SOLID, 0x00FF00u, 128u, NX789J_RGB_ZONE_ALL, 9u, false));
    assert(rgb_test_is_active() && rgb_test_errs() == 0u);

    hard_nack = true;
    uint32_t pre_resets = rgb_test_resets();
    assert(!rgb_test_apply(NX789J_RGB_MODE_SOLID, 0x00FF00u, 128u, NX789J_RGB_ZONE_ALL, 9u, false));
    assert(rgb_test_is_broken() && !rgb_test_is_active() && !rgb_test_reset_high());
    assert(gpio_level[173] == 0u && rgb_test_resets() == pre_resets + 1u);

    /* 8. Quiesce forces GPIO 173 low */
    reset_hw();
    rgb_test_reset_state();
    assert(rgb_test_probe() && gpio_level[173] == 1u);
    rgb_test_quiesce();
    assert(gpio_level[173] == 0u && !rgb_test_is_active());

    /* 9. Hard redline: GPIO 7 NEVER touched */
    assert(gpio7_ops == 0u);
    printf("ALL_NX789J_RGB_HOST_TESTS_PASSED\n");
    return 0;
}
"""


def main():
    with tempfile.TemporaryDirectory(prefix="rgb_host_test_") as td:
        tp = Path(td)
        hp = tp / "harness.c"
        hp.write_text(HARNESS_C, encoding="utf-8")
        bin_p = tp / "test_rgb"
        cmd = [
            "clang",
            "-std=c11",
            "-O1",
            "-g",
            "-Wall",
            "-Wextra",
            "-Werror",
            "-fsanitize=address,undefined" if sys.platform == "darwin" else "-fsanitize=address,leak,undefined",
            "-DHAKIOS_RGB_HOST_TEST",
            f"-I{RGB_H_DIR}",
            str(RGB_C),
            str(hp),
            "-o",
            str(bin_p),
        ]
        print("+", " ".join(cmd), flush=True)
        subprocess.run(cmd, check=True)
        run_cmd = [str(bin_p)]
        override = os.getenv("NX789J_RGB_REF_DIR")
        refs = Path(override) if override else DEFAULT_REF_DIR
        if override or refs.is_dir():
            if not refs.is_dir():
                raise SystemExit("NX789J_RGB_REF_DIR must point to an existing directory")
            run_cmd.append(str(refs))
        else:
            print("SKIP: stock RGB packet comparison (set NX789J_RGB_REF_DIR)", flush=True)
        subprocess.run(run_cmd, check=True)
        if len(run_cmd) == 2:
            print("PASS: all five stock RGB packet comparisons")


if __name__ == "__main__":
    main()
