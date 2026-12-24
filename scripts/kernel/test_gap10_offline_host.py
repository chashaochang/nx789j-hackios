#!/usr/bin/env python3
"""Host ASan+UBSan and GCC -O2 -Werror unit tests + manifest/plist/shell audit for gap10."""
from __future__ import annotations

import json
import os
import plistlib
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
GAP_SRC = REPO / "userland/gap10"
STAGE_DIR = Path(os.environ.get("NX789J_GAP10_STAGE", REPO / "out/gap10"))

TEST_C = r'''
#include <assert.h>
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "rw_battery_health_core.h"
#include "rw_powerlog_core.h"
#include "rw_pedometer_core.h"
#include "rw_nfc_core.h"
#include "rw_otg_fs_core.h"

static uint8_t *g_img = NULL;
static uint64_t g_img_secs = 0;

static int mem_read_sectors(void *ctx, uint64_t lba, uint32_t count, uint8_t *buf) {
    (void)ctx;
    if (lba >= g_img_secs || count > g_img_secs - lba) return -1;
    memcpy(buf, g_img + lba * 512ULL, (size_t)count * 512u);
    return 0;
}

static void wr_le16(uint8_t *p, uint16_t v) { p[0] = (uint8_t)v; p[1] = (uint8_t)(v >> 8); }
static void wr_le32(uint8_t *p, uint32_t v) {
    p[0] = (uint8_t)v; p[1] = (uint8_t)(v >> 8); p[2] = (uint8_t)(v >> 16); p[3] = (uint8_t)(v >> 24);
}
static void wr_le64(uint8_t *p, uint64_t v) {
    wr_le32(p, (uint32_t)v); wr_le32(p + 4, (uint32_t)(v >> 32));
}

static void test_battery_health(void) {
    rw_bh_metrics_t m;
    rw_bh_summary_t s;
    memset(&m, 0, sizeof(m));
    m.full_mah = 7200;
    m.design_mah = 7050;
    m.cycle_count = 42;
    m.temp_hundredths_c = 3424;
    m.external_connected = true;
    m.is_charging = true;
    assert(rw_bh_parse_pd_stats("online=1 real_type=8 pps=1 epr=0 live_mv=9000 live_ma=3050 live_mw=27450 max_w=65 pmic_wr=0", &m));
    rw_bh_build_summary(&m, &s);
    assert(s.max_capacity_pct == 100u);
    assert(s.cycle_count == 42u);
    assert(s.pmic_readonly_ok);
    assert(!s.is_service_recommended);
    assert(s.live_deci_w == 275);
    assert(s.temp_deci_c == 342);
    assert(strstr(s.charge_status_zh, "PD PPS") != NULL);
    assert(strstr(s.charge_status_zh, "27.5 W") != NULL);
    assert(strstr(s.summary_zh, "100%") != NULL);

    /* Degraded battery < 80% + pmic_wr != 0 detection */
    memset(&m, 0, sizeof(m));
    m.full_mah = 5200;
    m.design_mah = 7050;
    m.pmic_writes = 1;
    rw_bh_build_summary(&m, &s);
    assert(s.max_capacity_pct == 74u);
    assert(s.is_service_recommended);
    assert(!s.pmic_readonly_ok);

    /* Extreme clamping */
    uint32_t ef = 0, ed = 0;
    assert(rw_bh_compute_health_pct(1000, 7050, &ef, &ed) == 50u);
    assert(rw_bh_compute_health_pct(0, 0, &ef, &ed) == 100u);
    assert(ed == 7050u);
    assert(rw_bh_should_strip_unknown_specifier_id("PPC_BATTERY_HEALTH_UNKNOWN"));
    assert(!rw_bh_should_strip_unknown_specifier_id("BATTERY_HEALTH_ID"));
    printf("test_battery_health PASS\n");
}

static void test_powerlog(void) {
    rw_pl_config_t cfg;
    rw_pl_config_init(&cfg);
    assert(rw_pl_op_allowed("PLBatteryAgent", &cfg));
    assert(rw_pl_op_allowed("PLStorageOperator", &cfg));
    assert(rw_pl_op_allowed("PLAppTimeService", &cfg));
    assert(rw_pl_op_allowed("PLAggregateUsageService", &cfg));
    assert(rw_pl_op_allowed("PLSpringBoardAgent", &cfg));
    assert(!rw_pl_op_allowed("PLIOReportAgent", &cfg));
    assert(!rw_pl_op_allowed("PLSMCAgent", &cfg));
    assert(!rw_pl_op_allowed("PLBBAgent", &cfg));
    assert(!rw_pl_op_allowed("PLCLPCAgent", &cfg));
    assert(!rw_pl_op_allowed("PLDisplayAgent", &cfg));
    assert(!rw_pl_op_allowed("PLSleepWakeAgent", &cfg));
    assert(!rw_pl_op_allowed("PLProcessMonitorAgent", &cfg));
    assert(!rw_pl_op_allowed("PLThermalMonitorService", &cfg));
    assert(!rw_pl_op_allowed("PLUnknownMysteryAgent", &cfg));

    /* curated + log=1 keeps unknown operators blocked while enabling logging */
    rw_pl_config_init(&cfg);
    rw_pl_config_parse(&cfg, "mode=curated\nlog=1\n");
    assert(cfg.mode == RW_PL_MODE_CURATED && cfg.log_ops);
    assert(!rw_pl_op_allowed("PLUnknownMysteryAgent", &cfg));
    assert(rw_pl_op_allowed("PLBatteryAgent", &cfg));

    /* mode=diag + deny=* blocks every operator (including kAllow) */
    rw_pl_config_init(&cfg);
    rw_pl_config_parse(&cfg, "mode=diag\ndeny=*\n");
    assert(cfg.mode == RW_PL_MODE_DIAG && cfg.log_ops);
    assert(!rw_pl_op_allowed("PLBatteryAgent", &cfg));
    assert(!rw_pl_op_allowed("PLUnknownMysteryAgent", &cfg));

    rw_pl_config_init(&cfg);
    rw_pl_config_parse(&cfg, "# comment\nmode=diag\ndeny=PLBaseband*\nallow=PLCustom*\n");
    assert(cfg.mode == RW_PL_MODE_DIAG);
    assert(rw_pl_op_allowed("PLUnknownMysteryAgent", &cfg));
    assert(!rw_pl_op_allowed("PLBasebandAgent", &cfg));
    assert(rw_pl_op_allowed("PLCustomAgent", &cfg));

    assert(rw_pl_is_target_process("PerfPowerServices_rw"));
    assert(rw_pl_is_target_process("powerlogHelperd"));
    assert(!rw_pl_is_target_process("SpringBoard"));

    rw_pl_watchdog_t wd;
    rw_pl_watchdog_init(&wd);
    uint64_t dc = 0, dw = 0;
    assert(!rw_pl_watchdog_step(&wd, 0, 0, &dc, &dw));
    assert(!rw_pl_watchdog_step(&wd, 10000, 9000000, &dc, &dw));
    assert(!rw_pl_watchdog_step(&wd, 20000, 18000000, &dc, &dw));
    assert(rw_pl_watchdog_step(&wd, 30000, 27000000, &dc, &dw));
    /* Reset streak on cool window */
    assert(!rw_pl_watchdog_step(&wd, 40000, 27100000, &dc, &dw));
    assert(!rw_pl_watchdog_step(&wd, 50000, 36000000, &dc, &dw));
    printf("test_powerlog PASS\n");
}

static void test_pedometer(void) {
    rw_pedo_detector_t d;
    rw_pedo_detector_init(&d);
    /* Static 1g noise + desk tap (<180ms apart) */
    uint32_t static_steps = 0;
    for (uint64_t t = 0; t < 4000; t += 40) {
        int32_t az = 1000 + (int32_t)((t % 80 == 0) ? 12 : -12);
        if (rw_pedo_detector_step(&d, 0, 0, az, t)) static_steps++;
    }
    assert(static_steps == 0u);

    /* Synthetic 1.8 Hz walking (period ~555 ms, +/- 450 mg vertical swing) */
    rw_pedo_detector_init(&d);
    uint32_t walk_steps = 0;
    for (uint64_t t = 0; t < 10000; t += 40) {
        double phase = 2.0 * 3.141592653589793 * 1.8 * ((double)t / 1000.0);
        int32_t az = 1000 + (int32_t)(450.0 * sin(phase));
        if (rw_pedo_detector_step(&d, 0, 0, az, t)) walk_steps++;
    }
    assert(walk_steps >= 14u && walk_steps <= 20u);

    rw_pedo_store_t st;
    rw_pedo_store_init(&st);
    rw_pedo_store_add(&st, 20261222, 1200);
    rw_pedo_store_add(&st, 20261223, 345);
    rw_pedo_store_add(&st, 20261223, 55);
    assert(rw_pedo_store_query_range(&st, 20261223, 20261223) == 400u);
    assert(rw_pedo_store_query_range(&st, 20261222, 20261223) == 1600u);
    assert(fabs(rw_pedo_steps_to_distance_m(1000) - 720.0) < 0.01);
    printf("test_pedometer PASS (walk_steps=%u)\n", walk_steps);
}

static void test_nfc_core(void) {
    const uint8_t ppse[] = { 0x32, 0x50, 0x41, 0x59, 0x2E, 0x53, 0x59, 0x53 };
    const uint8_t visa[] = { 0xA0, 0x00, 0x00, 0x00, 0x03, 0x10, 0x10 };
    const uint8_t ndef_aid[] = { 0xD2, 0x76, 0x00, 0x00, 0x85, 0x01, 0x01 };
    assert(rw_nfc_is_blocked_payment_aid(ppse, sizeof(ppse)));
    assert(rw_nfc_is_blocked_payment_aid(visa, sizeof(visa)));
    assert(!rw_nfc_is_blocked_payment_aid(ndef_aid, sizeof(ndef_aid)));

    /* Raw NDEF short record: URI "https://example.com" */
    const uint8_t raw_uri[] = { 0xD1, 0x01, 0x0C, 'U', 0x04, 'e', 'x', 'a', 'm', 'p', 'l', 'e', '.', 'c', 'o', 'm' };
    rw_nfc_ndef_rec_t rec;
    assert(rw_nfc_parse_ndef_record(raw_uri, sizeof(raw_uri), &rec) == 0);
    assert(rec.tnf == 1u && rec.type_len == 1u && rec.type[0] == 'U' && rec.payload_len == 12u);
    assert(rw_nfc_parse_ndef_record(raw_uri, 5, &rec) < 0); /* truncated */

    const char *json = "{\"seq\":1,\"uid\":\"04AABBCC\",\"tech\":\"NFC-A\",\"proto\":2,\"sak\":0,\"ndef\":{\"tnf\":1,\"type\":\"U\",\"text\":\"https://hakios.local\"}}\n";
    assert(rw_nfc_json_tag_to_ndef(json, &rec) == 0);
    assert(rec.type[0] == 'U' && rec.payload[0] == 0x00);
    assert(memcmp(rec.payload + 1, "https://hakios.local", 20) == 0);
    printf("test_nfc_core PASS\n");
}

static void test_otg_fat32_and_exfat(void) {
    assert(!rw_otg_can_switch_to_host(true, 0, false));
    assert(rw_otg_can_switch_to_host(true, 0, true));
    assert(rw_otg_can_switch_to_host(false, 0, false));

    /* Build synthetic 128-sector MBR + FAT32 disk image */
    g_img_secs = 128;
    g_img = (uint8_t *)calloc(g_img_secs, 512u);
    assert(g_img != NULL);
    /* MBR partition 0: type 0x0C FAT32, start LBA 16, count 112 */
    g_img[446 + 4] = 0x0C;
    wr_le32(g_img + 446 + 8, 16);
    wr_le32(g_img + 446 + 12, 112);
    wr_le16(g_img + 510, 0xAA55);
    /* FAT32 VBR at LBA 16: rsvd=2, nfats=1, fatsz=4, spc=1, root_clus=2 */
    uint8_t *vbr = g_img + 16 * 512;
    wr_le16(vbr + 11, 512);
    vbr[13] = 1;
    wr_le16(vbr + 14, 2);
    vbr[16] = 1;
    wr_le32(vbr + 32, 112);
    wr_le32(vbr + 36, 4);
    wr_le32(vbr + 44, 2);
    memcpy(vbr + 82, "FAT32   ", 8);
    wr_le16(vbr + 510, 0xAA55);
    /* FAT at LBA 18: cluster 2 (root)=EOC, cluster 3 -> 4, cluster 4 -> EOC */
    uint8_t *fat = g_img + 18 * 512;
    wr_le32(fat + 2 * 4, 0x0FFFFFFFu);
    wr_le32(fat + 3 * 4, 4u);
    wr_le32(fat + 4 * 4, 0x0FFFFFFFu);
    /* Data region starts at LBA 16 + 2 + 4 = 22 (cluster 2) */
    uint8_t *root = g_img + 22 * 512;
    /* VFAT LFN entry for "hello_world.txt" */
    uint8_t *lfn2 = root;
    lfn2[0] = 0x42; lfn2[11] = 0x0F;
    const uint16_t part2[] = { 'x','t',0,0xFFFF,0xFFFF,0xFFFF,0xFFFF,0xFFFF,0xFFFF,0xFFFF,0xFFFF,0xFFFF,0xFFFF };
    for (int i = 0; i < 5; i++) wr_le16(lfn2 + 1 + i * 2, part2[i]);
    for (int i = 0; i < 6; i++) wr_le16(lfn2 + 14 + i * 2, part2[5 + i]);
    for (int i = 0; i < 2; i++) wr_le16(lfn2 + 28 + i * 2, part2[11 + i]);
    uint8_t *lfn1 = root + 32;
    lfn1[0] = 0x01; lfn1[11] = 0x0F;
    const uint16_t part1[] = { 'h','e','l','l','o','_','w','o','r','l','d','.','t' };
    for (int i = 0; i < 5; i++) wr_le16(lfn1 + 1 + i * 2, part1[i]);
    for (int i = 0; i < 6; i++) wr_le16(lfn1 + 14 + i * 2, part1[5 + i]);
    for (int i = 0; i < 2; i++) wr_le16(lfn1 + 28 + i * 2, part1[11 + i]);
    uint8_t *sfn = root + 64;
    memcpy(sfn, "HELLO_~1TXT", 11);
    sfn[11] = 0x20;
    wr_le16(sfn + 26, 3);
    wr_le32(sfn + 28, 600);
    memset(g_img + 23 * 512, 'A', 512);
    memset(g_img + 24 * 512, 'B', 88);

    rw_otg_bdev_t bd = { .ctx = NULL, .read_sectors = mem_read_sectors, .total_sectors = g_img_secs };
    rw_otg_part_t parts[4];
    uint32_t pcnt = 0;
    assert(rw_otg_scan_partitions(&bd, parts, 4, &pcnt) == 0 && pcnt == 1);
    rw_otg_vol_t vol;
    assert(rw_otg_mount_vol(&bd, parts[0].start_lba, &vol) == 0 && vol.type == RW_OTG_FS_FAT32);
    rw_otg_dirent_t ents[8];
    uint32_t ecnt = 0;
    assert(rw_otg_list_dir(&bd, &vol, vol.root_cluster, ents, 8, &ecnt) == 0 && ecnt == 1);
    assert(strcmp(ents[0].name, "hello_world.txt") == 0);
    uint8_t fbuf[1024];
    size_t got = 0;
    assert(rw_otg_read_file(&bd, &vol, &ents[0], fbuf, sizeof(fbuf), &got) == 0 && got == 600);
    assert(fbuf[0] == 'A' && fbuf[511] == 'A' && fbuf[512] == 'B' && fbuf[599] == 'B');

    /* Corrupt FAT loop check: cluster 3 -> 3 must fail cleanly */
    wr_le32(fat + 3 * 4, 3u);
    assert(rw_otg_read_file(&bd, &vol, &ents[0], fbuf, sizeof(fbuf), &got) < 0);
    free(g_img);

    /* Synthetic GPT + exFAT image */
    g_img_secs = 128;
    g_img = (uint8_t *)calloc(g_img_secs, 512u);
    g_img[446 + 4] = 0xEE; wr_le16(g_img + 510, 0xAA55);
    memcpy(g_img + 512, "EFI PART", 8);
    wr_le64(g_img + 512 + 72, 2); wr_le32(g_img + 512 + 80, 4); wr_le32(g_img + 512 + 84, 128);
    uint8_t *ge = g_img + 2 * 512;
    ge[0] = 0xEB; /* non-zero type GUID */
    wr_le64(ge + 32, 16); wr_le64(ge + 40, 127);
    vbr = g_img + 16 * 512;
    memcpy(vbr + 3, "EXFAT   ", 8);
    wr_le32(vbr + 80, 4); wr_le32(vbr + 84, 4); wr_le32(vbr + 88, 16);
    wr_le32(vbr + 92, 64); wr_le32(vbr + 96, 2);
    vbr[108] = 9; vbr[109] = 0;
    wr_le16(vbr + 510, 0xAA55);
    root = g_img + (16 + 16) * 512;
    root[0] = 0x85; root[1] = 2; /* File entry, 2 secondary */
    root[32] = 0xC0; root[33] = 0x02; root[35] = 7; /* NoFatChain, len=7 */
    wr_le32(root + 32 + 20, 3); wr_le64(root + 32 + 24, 5);
    root[64] = 0xC1;
    const uint16_t exname[] = { 'a','.','t','x','t','\0',0 };
    for (int i = 0; i < 6; i++) wr_le16(root + 66 + i * 2, exname[i]);
    memcpy(g_img + (16 + 17) * 512, "EXFAT", 5);

    bd.total_sectors = g_img_secs;
    assert(rw_otg_scan_partitions(&bd, parts, 4, &pcnt) == 0 && pcnt == 1 && parts[0].is_gpt);
    assert(rw_otg_mount_vol(&bd, parts[0].start_lba, &vol) == 0 && vol.type == RW_OTG_FS_EXFAT);
    assert(rw_otg_list_dir(&bd, &vol, vol.root_cluster, ents, 8, &ecnt) == 0 && ecnt == 1);
    assert(strcmp(ents[0].name, "a.txt") == 0 && ents[0].no_fat_chain);
    assert(rw_otg_read_file(&bd, &vol, &ents[0], fbuf, sizeof(fbuf), &got) == 0 && got == 5);
    assert(memcmp(fbuf, "EXFAT", 5) == 0);
    free(g_img);
    printf("test_otg_fat32_and_exfat PASS\n");
}

int main(void) {
    test_battery_health();
    test_powerlog();
    test_pedometer();
    test_nfc_core();
    test_otg_fat32_and_exfat();
    printf("ALL_GAP10_CORE_TESTS_PASS\n");
    return 0;
}
'''


def test_als_helpers() -> None:
    src_py = (REPO / "scripts/userland/build_sensors_bridge_t114.py").read_text()
    marker_s = "/* ---- Gap10 Item 3: Under-display OLED ALS crosstalk compensation & hysteresis ---- */"
    marker_e = "#ifndef RW_SENSORS_BRIDGE_HOST_TEST"
    i = src_py.index(marker_s)
    j = src_py.index(marker_e, i)
    als_c = src_py[i:j]
    harness = f"""
#include <assert.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
{als_c}
int main(void) {{
    rw_als_cfg_t cfg;
    rw_sensors_als_cfg_init(&cfg);
    assert(cfg.enable_als_vhid && cfg.oled_crosstalk_max_lux == 140);
    rw_sensors_als_cfg_parse(&cfg, "enable_als_vhid=1\\noled_crosstalk_max_lux=120\\ndeadband_min_lux=5\\ndeadband_pct=10\\n");
    assert(cfg.oled_crosstalk_max_lux == 120 && cfg.deadband_min_lux == 5);
    assert(rw_sensors_als_compensate_lux(200, 50, 120) == 140);
    assert(rw_sensors_als_compensate_lux(30, 100, 120) == 0);
    rw_als_filter_t flt = {{ false, 0 }};
    assert(rw_sensors_als_should_emit(&flt, 100, &cfg));
    assert(!rw_sensors_als_should_emit(&flt, 105, &cfg));
    assert(rw_sensors_als_should_emit(&flt, 115, &cfg));
    printf("test_als_helpers PASS\\n");
    return 0;
}}
"""
    with tempfile.TemporaryDirectory(prefix="gap10_als_") as td:
        cfile = Path(td) / "als_test.c"
        binf = Path(td) / "als_test"
        cfile.write_text(harness)
        cc = shutil.which("clang") or shutil.which("gcc")
        assert cc is not None
        if Path(cc).name.startswith("clang"):
            r = subprocess.run([
                cc, "-fsanitize=address,undefined", "-fno-omit-frame-pointer",
                "-Wall", "-Wextra", "-Werror", "-O1", str(cfile), "-o", str(binf),
            ])
            if r.returncode != 0:
                subprocess.run([cc, "-Wall", "-Wextra", "-Werror", "-O2", str(cfile), "-o", str(binf)], check=True)
        else:
            subprocess.run([cc, "-Wall", "-Wextra", "-Werror", "-O2", str(cfile), "-o", str(binf)], check=True)
        subprocess.run([str(binf)], check=True)


def test_carkit_helper() -> None:
    src_py = (REPO / "scripts/userland/build_settings_fix_t113.py").read_text()
    marker_s = "static inline bool\nrw_settings_carkit_should_short_circuit(bool carkit_is_up)"
    i = src_py.index(marker_s)
    j = src_py.index("}", i) + 1
    ck_c = src_py[i:j]
    harness = f"""
#include <assert.h>
#include <stdbool.h>
#include <stdio.h>
{ck_c}
int main(void) {{
    assert(rw_settings_carkit_should_short_circuit(true) == false);
    assert(rw_settings_carkit_should_short_circuit(false) == true);
    printf("test_carkit_helper PASS\\n");
    return 0;
}}
"""
    with tempfile.TemporaryDirectory(prefix="gap10_ck_") as td:
        cfile = Path(td) / "ck_test.c"
        binf = Path(td) / "ck_test"
        cfile.write_text(harness)
        cc = shutil.which("clang") or shutil.which("gcc")
        assert cc is not None
        if Path(cc).name.startswith("clang"):
            r = subprocess.run([
                cc, "-fsanitize=address,undefined", "-fno-omit-frame-pointer",
                "-Wall", "-Wextra", "-Werror", "-O1", str(cfile), "-o", str(binf),
            ])
            if r.returncode != 0:
                subprocess.run([cc, "-Wall", "-Wextra", "-Werror", "-O2", str(cfile), "-o", str(binf)], check=True)
        else:
            subprocess.run([cc, "-Wall", "-Wextra", "-Werror", "-O2", str(cfile), "-o", str(binf)], check=True)
        subprocess.run([str(binf)], check=True)


def audit_stage_manifest() -> None:
    manifest_p = STAGE_DIR / "manifest.json"
    if not manifest_p.exists():
        print(f"ERROR: {manifest_p} missing! Run prepare_gap10_offline.py on loh first.")
        sys.exit(1)
    m = json.loads(manifest_p.read_text())
    assert len(m["items"]) == 10, f"Expected 10 items, got {len(m['items'])}"
    s = m["summary"]
    assert s["machservice_collisions"] == 0
    assert s["private_framework_links"] == 0
    assert s["unsigned_macho"] == 0
    assert s["projected_exec_inject_len"] < 4000

    for item_name, info in sorted(m["items"].items()):
        idir = STAGE_DIR / item_name
        assert idir.is_dir()
        sh_files = list(idir.glob("*.sh"))
        assert len(sh_files) >= 2, f"{item_name}: missing stage/rollback sh"
        for sh in sh_files:
            raw = sh.read_bytes()
            assert b"\r" not in raw, f"CRLF in {sh}"
            subprocess.run(["sh", "-n", str(sh)], check=True)
        for pl in idir.glob("*.plist"):
            d = plistlib.loads(pl.read_bytes())
            assert isinstance(d, dict)
            if pl.name.startswith("com.apple."):
                assert d.get("RunAtLoad") is False, f"{pl} must have RunAtLoad=False"
                assert "KeepAlive" not in d, f"{pl} must not have KeepAlive"
    print(f"audit_stage_manifest PASS (items=10, collisions=0, priv_fw=0, unsigned=0, proj_inj={s['projected_exec_inject_len']})")


def main() -> int:
    with tempfile.TemporaryDirectory(prefix="gap10_test_") as td:
        cfile = Path(td) / "gap10_test.c"
        cfile.write_text(TEST_C, encoding="utf-8")
        # Try clang with ASan+UBSan, then gcc -O2 -Werror
        clang = shutil.which("clang")
        if clang:
            bin_c = Path(td) / "gap10_clang"
            r = subprocess.run([
                clang, "-fsanitize=address,undefined", "-fno-omit-frame-pointer",
                "-Wall", "-Wextra", "-Werror", "-O1",
                f"-I{GAP_SRC}", str(cfile), "-lm", "-o", str(bin_c),
            ])
            if r.returncode == 0:
                subprocess.run([str(bin_c)], check=True)
            else:
                subprocess.run([
                    clang, "-Wall", "-Wextra", "-Werror", "-O2",
                    f"-I{GAP_SRC}", str(cfile), "-lm", "-o", str(bin_c),
                ], check=True)
                subprocess.run([str(bin_c)], check=True)
        gcc = shutil.which("gcc")
        if gcc:
            bin_g = Path(td) / "gap10_gcc"
            subprocess.run([
                gcc, "-Wall", "-Wextra", "-Werror", "-O2",
                f"-I{GAP_SRC}", str(cfile), "-lm", "-o", str(bin_g),
            ], check=True)
            subprocess.run([str(bin_g)], check=True)
        if not clang and not gcc:
            print("WARNING: neither clang nor gcc found on local host; run on loh.")
            return 2

    test_als_helpers()
    test_carkit_helper()
    audit_stage_manifest()
    print("TEST_GAP10_OFFLINE_HOST_OK")
    return 0


if __name__ == "__main__":
    sys.exit(main())
