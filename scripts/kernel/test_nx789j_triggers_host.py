#!/usr/bin/env python3
"""Host ASan+UBSan tests for NX789J AW96205 dual 520 Hz shoulder triggers driver."""
from __future__ import annotations

import os
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
SRC_C = ROOT / "patches/xnu-12377/added/bsd/dev/nx789j_triggers.c"
INC_DIR = ROOT / "patches/xnu-12377/added/bsd/sys"

TEST_HARNESS = r"""
#include <assert.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "nx789j_triggers.h"

struct mock_ic {
	uint32_t chipid;
	uint32_t regs[65536];
	bool     irq;
	bool     nack_read;
	bool     nack_write;
	int      writes;
	int      write_log_reg[64];
	uint32_t write_log_val[64];
	int      write_log_len;
	int      read_log_reg[64];
	int      read_log_len;
};

static struct mock_ic g_mock[2];
static struct nx789j_trig_touch_ev g_evs[64];
static int g_ev_count = 0;
static int g_ldob9_votes = 0;
static int g_delays_ms = 0;

static void mock_clear_logs(void)
{
	g_ev_count = 0;
	for (int i = 0; i < 2; i++) {
		g_mock[i].write_log_len = 0;
		g_mock[i].read_log_len = 0;
	}
}

static void mock_reset_all(void)
{
	memset(g_mock, 0, sizeof(g_mock));
	memset(g_evs, 0, sizeof(g_evs));
	g_ev_count = 0;
	g_ldob9_votes = 0;
	g_delays_ms = 0;
	for (int i = 0; i < 2; i++) {
		g_mock[i].chipid = NX789J_TRIG_CHIPID_AW96205;
		g_mock[i].regs[NX789J_TRIG_REG_CHIPID] = NX789J_TRIG_CHIPID_AW96205;
		g_mock[i].regs[NX789J_TRIG_REG_AOT_CAL] = 0x00000101u;
		g_mock[i].regs[NX789J_TRIG_REG_HOSTIRQEN] = NX789J_TRIG_HOSTIRQEN_DEFAULT;
		g_mock[i].regs[NX789J_TRIG_REG_CMD] = NX789J_TRIG_MODE_SLEEP;
	}
}

static int mock_i2c_read(uint32_t idx, uint8_t addr7, uint16_t reg, uint32_t *val)
{
	assert(idx < 2u);
	assert((idx == 0u && addr7 == NX789J_TRIG_SAR0_ADDR) ||
	       (idx == 1u && addr7 == NX789J_TRIG_SAR1_ADDR));
	if (g_mock[idx].read_log_len < 64) {
		g_mock[idx].read_log_reg[g_mock[idx].read_log_len++] = reg;
	}
	if (g_mock[idx].nack_read) {
		return -1;
	}
	*val = g_mock[idx].regs[reg];
	return 0;
}

static int mock_i2c_write(uint32_t idx, uint8_t addr7, uint16_t reg, uint32_t val)
{
	assert(idx < 2u);
	assert((idx == 0u && addr7 == NX789J_TRIG_SAR0_ADDR) ||
	       (idx == 1u && addr7 == NX789J_TRIG_SAR1_ADDR));
	assert(nx789j_trig_reg_write_allowed(reg));
	if (g_mock[idx].write_log_len < 64) {
		g_mock[idx].write_log_reg[g_mock[idx].write_log_len] = reg;
		g_mock[idx].write_log_val[g_mock[idx].write_log_len] = val;
		g_mock[idx].write_log_len++;
	}
	g_mock[idx].writes++;
	if (g_mock[idx].nack_write) {
		return -1;
	}
	g_mock[idx].regs[reg] = val;
	return 0;
}

static bool mock_irq_asserted(uint32_t idx)
{
	return idx < 2u && g_mock[idx].irq;
}

static void mock_delay_ms(uint32_t ms)
{
	g_delays_ms += (int)ms;
}

static void mock_touch_emit(uint32_t type, uint32_t slot, uint32_t x, uint32_t y)
{
	assert(g_ev_count < 64);
	g_evs[g_ev_count].type = type;
	g_evs[g_ev_count].slot = slot;
	g_evs[g_ev_count].x = x;
	g_evs[g_ev_count].y = y;
	g_ev_count++;
}

static int mock_vote_ldob9(bool enable)
{
	if (enable) g_ldob9_votes++;
	return 0;
}

static const struct nx789j_trig_host_ops g_ops = {
	.i2c_read = mock_i2c_read,
	.i2c_write = mock_i2c_write,
	.irq_asserted = mock_irq_asserted,
	.delay_ms = mock_delay_ms,
	.touch_emit = mock_touch_emit,
	.reg_vote_ldob9 = mock_vote_ldob9,
};

static void test_whitelist_and_wire_codec(void)
{
	assert(nx789j_trig_reg_write_allowed(0xFF10u));
	assert(nx789j_trig_reg_write_allowed(0x4408u));
	assert(nx789j_trig_reg_write_allowed(0x1A00u));
	assert(nx789j_trig_reg_write_allowed(0x4414u));
	assert(!nx789j_trig_reg_write_allowed(0x0000u));
	assert(!nx789j_trig_reg_write_allowed(0x1000u));
	assert(!nx789j_trig_reg_write_allowed(0x2000u));
	assert(!nx789j_trig_reg_write_allowed(0x4400u));
	assert(!nx789j_trig_reg_write_allowed(0xFF00u));
	assert(!nx789j_trig_reg_write_allowed(0xFFFFu));

	uint8_t pkt[7] = {0};
	nx789j_trig_pack_write(0x13u, 0x4408u, 0x12345678u, pkt);
	assert(pkt[0] == 0x26u);
	assert(pkt[1] == 0x44u && pkt[2] == 0x08u);
	assert(pkt[3] == 0x12u && pkt[4] == 0x34u && pkt[5] == 0x56u && pkt[6] == 0x78u);
	assert(nx789j_trig_unpack_be32(&pkt[3]) == 0x12345678u);
}

static void test_decode_and_map(void)
{
	assert(nx789j_trig_decode_stat0(0x0000u) == 0u);
	assert(nx789j_trig_decode_stat0(0x0001u) == 1u);
	assert(nx789j_trig_decode_stat0(0x0100u) == 2u);
	assert(nx789j_trig_decode_stat0(0x0101u) == 3u);
	assert(!nx789j_trig_stat_is_pressed(0u));
	assert(nx789j_trig_stat_is_pressed(1u));
	assert(!nx789j_trig_stat_is_pressed(2u));
	assert(nx789j_trig_stat_is_pressed(3u));

	assert(nx789j_trig_decode_diff(4096u) == 4);
	assert(nx789j_trig_decode_diff((uint32_t)(-2048)) == -2);

	uint32_t lx = 0, ly = 0, rx = 0, ry = 0;
	assert(nx789j_trig_parse_map("120, 340, 560, 780", &lx, &ly, &rx, &ry));
	assert(lx == 120 && ly == 340 && rx == 560 && ry == 780);
	assert(nx789j_trig_parse_map("9999,9999,5000,5000", &lx, &ly, &rx, &ry));
	assert(lx == 1215 && ly == 2687 && rx == 1215 && ry == 2687);
	assert(!nx789j_trig_parse_map("120,340,560", &lx, &ly, &rx, &ry));
	assert(!nx789j_trig_parse_map("abc,1,2,3", &lx, &ly, &rx, &ry));
	assert(!nx789j_trig_parse_map("1,2,3,4x", &lx, &ly, &rx, &ry));
}

static void test_fail_closed_bad_chipid(void)
{
	mock_reset_all();
	g_mock[0].regs[NX789J_TRIG_REG_CHIPID] = 0xdeadbeefu;
	g_mock[1].regs[NX789J_TRIG_REG_CHIPID] = 0x00000000u;
	nx789j_trig_host_reset(&g_ops);
	assert(nx789j_trig_host_probe() == -1);
	assert(g_ldob9_votes == 1);
	/* Only wake pulse allowed during failed probe; never writes CMD/AOT. */
	for (int i = 0; i < 2; i++) {
		for (int j = 0; j < g_mock[i].write_log_len; j++) {
			assert(g_mock[i].write_log_reg[j] == NX789J_TRIG_REG_WAKE);
		}
	}
	mock_clear_logs();
	nx789j_trig_host_set_enable(1);
	assert(g_mock[0].write_log_len == 0 && g_mock[1].write_log_len == 0);
}

static void test_lifecycle_edges_and_stuck_touch_release(void)
{
	char stats[256];
	mock_reset_all();
	nx789j_trig_host_reset(&g_ops);
	assert(nx789j_trig_host_probe() == 0);
	assert(g_mock[0].regs[NX789J_TRIG_REG_CMD] == NX789J_TRIG_MODE_SLEEP);
	assert(g_mock[1].regs[NX789J_TRIG_REG_CMD] == NX789J_TRIG_MODE_SLEEP);

	mock_clear_logs();
	nx789j_trig_host_set_enable(1);
	assert(g_mock[0].regs[NX789J_TRIG_REG_CMD] == NX789J_TRIG_MODE_ACTIVE);
	assert(g_mock[1].regs[NX789J_TRIG_REG_CMD] == NX789J_TRIG_MODE_ACTIVE);
	assert((g_mock[0].regs[NX789J_TRIG_REG_AOT_CAL] & 0xFF00u) == 0xFF00u);

	/* Press sar0 state 0->1 -> DOWN on slot 10; 1->3 no duplicate DOWN */
	g_mock[0].irq = true;
	g_mock[0].regs[NX789J_TRIG_REG_STAT0] = 0x0001u;
	g_mock[0].regs[NX789J_TRIG_REG_DIFF_CH0] = 5120u;
	nx789j_trig_host_poll_once(false, false);
	assert(g_ev_count == 1);
	assert(g_evs[0].type == NX789J_TRIG_TOUCH_DOWN && g_evs[0].slot == NX789J_TRIG_SLOT_LEFT);

	g_mock[0].regs[NX789J_TRIG_REG_STAT0] = 0x0101u;
	nx789j_trig_host_poll_once(false, false);
	assert(g_ev_count == 1);

	/* Panel sleep while sar0 held MUST emit UP and enter SLEEP mode */
	nx789j_trig_host_panel_sleep();
	assert(g_ev_count == 2);
	assert(g_evs[1].type == NX789J_TRIG_TOUCH_UP && g_evs[1].slot == NX789J_TRIG_SLOT_LEFT);
	assert(g_evs[1].x == g_evs[0].x && g_evs[1].y == g_evs[0].y);
	assert(g_mock[0].regs[NX789J_TRIG_REG_CMD] == NX789J_TRIG_MODE_SLEEP);

	/* Panel wake restores ACTIVE mode; finger lifted during sleep */
	g_mock[0].irq = false;
	g_mock[0].regs[NX789J_TRIG_REG_STAT0] = 0x0000u;
	nx789j_trig_host_panel_wake();
	assert(g_mock[0].regs[NX789J_TRIG_REG_CMD] == NX789J_TRIG_MODE_ACTIVE);

	/* Press sar1 and disable -> MUST emit UP at exact mapped coords */
	assert(nx789j_trig_host_set_map("100,200,300,2000") == 0);
	g_mock[1].irq = true;
	g_mock[1].regs[NX789J_TRIG_REG_STAT0] = 0x0001u;
	nx789j_trig_host_poll_once(false, true);
	assert(g_ev_count == 3);
	assert(g_evs[2].type == NX789J_TRIG_TOUCH_DOWN && g_evs[2].slot == NX789J_TRIG_SLOT_RIGHT);

	nx789j_trig_host_set_enable(0);
	assert(g_ev_count == 4);
	assert(g_evs[3].type == NX789J_TRIG_TOUCH_UP && g_evs[3].slot == NX789J_TRIG_SLOT_RIGHT);
	assert(g_evs[3].x == g_evs[2].x && g_evs[3].y == g_evs[2].y);

	/* AOT triggers RMW |= 0xFF00 */
	g_mock[0].regs[NX789J_TRIG_REG_AOT_CAL] = 0x00000001u;
	assert(nx789j_trig_host_aot() == 0);
	assert(g_mock[0].regs[NX789J_TRIG_REG_AOT_CAL] == 0x0000FF01u);

	nx789j_trig_host_format_stats(stats, sizeof(stats));
	assert(strstr(stats, "sar0=0x20226205(ok=1") != NULL);
	assert(strstr(stats, "sar1=0x20226205(ok=1") != NULL);
	assert(strstr(stats, "diff=5") != NULL);
	assert(strstr(stats, "aot=1") != NULL);
}

int main(void)
{
	test_whitelist_and_wire_codec();
	test_decode_and_map();
	test_fail_closed_bad_chipid();
	test_lifecycle_edges_and_stuck_touch_release();
	printf("NX789J_TRIGGERS_HOST_TESTS_OK\n");
	return 0;
}
"""


def main() -> None:
    if not SRC_C.is_file():
        raise FileNotFoundError(f"Missing driver source: {SRC_C}")
    with tempfile.TemporaryDirectory(prefix="nx789j_trig_test_") as td:
        tdir = Path(td)
        harness = tdir / "harness.c"
        harness.write_text(TEST_HARNESS, encoding="utf-8")
        exe = tdir / "test_triggers"
        san = ["-fsanitize=address,undefined"]
        if sys.platform != "darwin":
            san.append("-fsanitize=leak")
        cmd = [
            "clang",
            "-O2",
            "-g",
            "-Wall",
            "-Wextra",
            "-Werror",
            "-DHAKIOS_TRIGGERS_HOST_TEST",
            *san,
            f"-I{INC_DIR}",
            str(SRC_C),
            str(harness),
            "-o",
            str(exe),
        ]
        subprocess.run(cmd, check=True)
        env = os.environ.copy()
        if sys.platform == "darwin":
            env["ASAN_OPTIONS"] = "halt_on_error=1:abort_on_error=1"
        else:
            env["ASAN_OPTIONS"] = "detect_leaks=1:halt_on_error=1:abort_on_error=1"
        env["UBSAN_OPTIONS"] = "print_stacktrace=1:halt_on_error=1"
        out = subprocess.check_output([str(exe)], env=env, text=True)
        print(out, end="")
        assert "NX789J_TRIGGERS_HOST_TESTS_OK" in out


if __name__ == "__main__":
    main()
