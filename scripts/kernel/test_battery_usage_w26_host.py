#!/usr/bin/env python3
"""Host ASan+UBSan, GCC -O2 -Werror, and static native-UI audit for W26 BatteryUsageUI updates."""
from __future__ import annotations

import subprocess
import tempfile
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
GAP = REPO / "userland/gap10"
M_FILE = GAP / "RedwoodBatteryHealth.m"
H_FILE = GAP / "rw_battery_health_core.h"

TEST_C = r'''
#include <assert.h>
#include <stdio.h>
#include <string.h>
#include "rw_battery_health_core.h"

int main(void) {
    /* Clamp level percentage bounds */
    assert(rw_bh_clamp_level_pct(0, 100) == 0);
    assert(rw_bh_clamp_level_pct(73, 100) == 73);
    assert(rw_bh_clamp_level_pct(100, 0) == 100);
    assert(rw_bh_clamp_level_pct(-1, 100) == 100);
    assert(rw_bh_clamp_level_pct(101, 0) == 0);
    assert(rw_bh_clamp_level_pct(250, 150) == 100);
    assert(rw_bh_clamp_level_pct(-5, -5) == 0);

    /* All 8 boolean combinations of charging icon status */
    assert(strcmp(rw_bh_charging_icon_status(false, false, false), "Disconnected") == 0);
    assert(strcmp(rw_bh_charging_icon_status(false, false, true),  "Disconnected") == 0);
    assert(strcmp(rw_bh_charging_icon_status(false, true,  false), "Charging") == 0);
    assert(strcmp(rw_bh_charging_icon_status(false, true,  true),  "Charging") == 0);
    assert(strcmp(rw_bh_charging_icon_status(true,  false, false), "Charging") == 0);
    assert(strcmp(rw_bh_charging_icon_status(true,  false, true),  "Charging Completed") == 0);
    assert(strcmp(rw_bh_charging_icon_status(true,  true,  false), "Charging") == 0);
    assert(strcmp(rw_bh_charging_icon_status(true,  true,  true),  "Charging") == 0);

    printf("TEST_BATTERY_USAGE_W26_CORE_PASS\n");
    return 0;
}
'''


def main() -> int:
    m_bytes = M_FILE.read_bytes()
    h_bytes = H_FILE.read_bytes()
    assert b"\r" not in m_bytes and b"\r" not in h_bytes, "CRLF detected!"
    m_txt = m_bytes.decode("utf-8")

    # Static native-UI & safety invariants
    for bad in ("PrivateFrameworks", "pmic_wr", "ADSP", "SM8750", "NX789J", "/dev/console", "BatteryHealthUIInformation"):
        assert bad not in m_txt, f"forbidden token in RedwoodBatteryHealth.m: {bad}"
    for req in (
        "RW_BH_DISABLE_FLAG",
        "com.apple.powerlogHelperd.XPCService",
        "bootstrap_look_up",
        "BatteryUsageQueryModule",
        "PLBatteryUIBackendModel",
        "ChargingStateProvider",
        "mach_port_deallocate",
    ):
        assert req in m_txt, f"missing required guard/hook: {req}"
    print("[1/3] Static native-UI & pass-through invariants PASS")

    with tempfile.TemporaryDirectory(prefix="w26_bu_", dir="/tmp") as td_s:
        td = Path(td_s)
        cfile = td / "t_bu.c"
        cfile.write_text(TEST_C, encoding="utf-8")
        subprocess.run([
            "clang", "-std=gnu11", "-O1", "-g", "-Wall", "-Wextra", "-Werror",
            "-fsanitize=address,undefined", "-fno-sanitize-recover=all",
            "-I", str(GAP), str(cfile), "-o", str(td / "t_bu_clang"),
        ], check=True)
        subprocess.run([str(td / "t_bu_clang")], check=True)
        print("[2/3] Clang ASan+UBSan PASS")

        subprocess.run([
            "gcc", "-std=gnu11", "-O2", "-Wall", "-Wextra", "-Werror",
            "-I", str(GAP), str(cfile), "-o", str(td / "t_bu_gcc"),
        ], check=True)
        subprocess.run([str(td / "t_bu_gcc")], check=True)
        print("[3/3] GCC -O2 -Werror PASS")
    print("TEST_BATTERY_USAGE_W26_HOST_PASS")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
