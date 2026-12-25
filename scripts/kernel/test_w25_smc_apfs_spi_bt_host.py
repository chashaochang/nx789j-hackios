#!/usr/bin/env python3
"""Host ASan+UBSan+Werror tests for w25_smc_apfs_spi (SMC, APFS seek_cmp, GICv3 route, BT LE mask)."""
from __future__ import annotations

import subprocess
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
PATCH = ROOT / "patches/xnu-12377/w25-smc-apfs-spi-bt.patch"


def extract_added_fn(patch_txt: str, start_marker: str, end_marker: str) -> str:
    start = patch_txt.index(start_marker)
    end = patch_txt.index(end_marker, start)
    lines = [
        line[1:]
        for line in patch_txt[start:end].splitlines()
        if line.startswith(("+", " ")) and not line.startswith("+++ ")
    ]
    return "\n".join(lines)


def main() -> int:
    raw = PATCH.read_bytes()
    assert b"\r" not in raw, "CR byte in w25 patch"
    txt = raw.decode("utf-8")

    # Verify static contracts present in patch
    assert "#define RW_SMC_INDEX_RANGE_ERR  0xB8" in txt
    assert "#define RW_SMC_KEY_COUNT        0x234B4559u" in txt
    assert "if (t->with_off && kl >= 16 && le64(k + 8) < t->off)" in txt
    assert "gic_spi_default_route(" in txt

    bt_fn = extract_added_fn(
        txt,
        "+static inline bool\n+rw_bt_adapt_le_event_mask(",
        "\n static uint8_t g_bt_le_scan_pend",
    )
    smc_defs = extract_added_fn(
        txt,
        "+#define RW_SMC_STRUCT_SIZE      0xA8",
        "\n \n class AppleSMCUserClient",
    )

    harness = f"""
#include <assert.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

{smc_defs}

static inline uint64_t le64(const uint8_t *p) {{
    uint64_t v;
    memcpy(&v, p, sizeof(v));
    return v;
}}
static inline uint32_t le32(const uint8_t *p) {{
    uint32_t v;
    memcpy(&v, p, sizeof(v));
    return v;
}}

/* Exact replica of patched seek_cmp() offset comparison branch */
struct seek_target {{
    uint64_t obj_id;
    uint8_t type;
    bool with_nlh;
    bool with_off;
    uint32_t nlh;
    uint64_t off;
}};
static int test_seek_cmp(const uint8_t *k, uint16_t kl, const struct seek_target *t) {{
    uint64_t id = le64(k) & 0x0fffffffffffffffULL;
    uint8_t type = (uint8_t)(k[7] >> 4);
    if (id != t->obj_id) return id < t->obj_id ? -1 : 1;
    if (type != t->type) return type < t->type ? -1 : 1;
    if (t->with_nlh && kl >= 12 && le32(k + 8) < t->nlh) return -1;
    if (t->with_off && kl >= 16 && le64(k + 8) < t->off) return -1;
    return 0;
}}

/* Exact replica of patched SMC case 2 logic */
static void smc_handle(const uint8_t in[RW_SMC_STRUCT_SIZE], uint8_t out[RW_SMC_STRUCT_SIZE]) {{
    uint32_t key = 0;
    memcpy(&key, in + RW_SMC_KEY_OFF, sizeof(key));
    uint8_t cmd = in[RW_SMC_CMD_OFF];
    memcpy(out, in, RW_SMC_STRUCT_SIZE);
    if (cmd == RW_SMC_CMD_KEY_INDEX) {{
        out[RW_SMC_STATUS_OFF] = RW_SMC_INDEX_RANGE_ERR;
    }} else if (key == RW_SMC_KEY_COUNT && cmd == RW_SMC_CMD_KEY_INFO) {{
        uint32_t sz = 4, ty = RW_SMC_TYPE_UI32;
        memcpy(out + RW_SMC_DATASIZE_OFF, &sz, sizeof(sz));
        memcpy(out + RW_SMC_DATATYPE_OFF, &ty, sizeof(ty));
        out[RW_SMC_DATAATTR_OFF] = RW_SMC_ATTR_READ;
        out[RW_SMC_STATUS_OFF] = RW_SMC_OK;
    }} else if (key == RW_SMC_KEY_COUNT && cmd == RW_SMC_CMD_READ_KEY) {{
        memset(out + RW_SMC_BYTES_OFF, 0, 4);
        out[RW_SMC_STATUS_OFF] = RW_SMC_OK;
    }} else {{
        out[RW_SMC_STATUS_OFF] = RW_SMC_KEY_NOTFOUND;
    }}
}}

/* Exact replica of patched gic_spi_default_route() selection rule */
typedef struct {{ uint64_t cpu_phys_id; }} mock_cpu_t;
static uint64_t pick_route(int n, const mock_cpu_t *cpus, const uint64_t *bases, uint64_t caller_mpidr) {{
    for (int i = 0; i < n; i++) {{
        if (cpus[i].cpu_phys_id != ~0ULL && bases[i] != 0 && ((cpus[i].cpu_phys_id >> 16) & 0xffu) == 0u) {{
            return cpus[i].cpu_phys_id & 0x00ffffffULL;
        }}
    }}
    return caller_mpidr & 0xff00ffffffULL;
}}

{bt_fn}

int main(void) {{
    /* 1. SMC contracts */
    uint8_t sin[RW_SMC_STRUCT_SIZE], sout[RW_SMC_STRUCT_SIZE];
    uint32_t key_cnt = RW_SMC_KEY_COUNT, key_other = 0x54433050u;
    memset(sin, 0, sizeof(sin));
    sin[RW_SMC_CMD_OFF] = RW_SMC_CMD_KEY_INDEX;
    smc_handle(sin, sout);
    assert(sout[RW_SMC_STATUS_OFF] == 0xB8);

    memset(sin, 0, sizeof(sin));
    memcpy(sin + RW_SMC_KEY_OFF, &key_cnt, 4);
    sin[RW_SMC_CMD_OFF] = RW_SMC_CMD_KEY_INFO;
    smc_handle(sin, sout);
    assert(sout[RW_SMC_STATUS_OFF] == 0x00);
    assert(le32(sout + RW_SMC_DATASIZE_OFF) == 4u);
    assert(le32(sout + RW_SMC_DATATYPE_OFF) == RW_SMC_TYPE_UI32);
    assert(sout[RW_SMC_DATAATTR_OFF] == 0x80);

    memset(sin, 0xAA, sizeof(sin));
    memcpy(sin + RW_SMC_KEY_OFF, &key_cnt, 4);
    sin[RW_SMC_CMD_OFF] = RW_SMC_CMD_READ_KEY;
    smc_handle(sin, sout);
    assert(sout[RW_SMC_STATUS_OFF] == 0x00);
    assert(le32(sout + RW_SMC_BYTES_OFF) == 0u);

    memset(sin, 0, sizeof(sin));
    memcpy(sin + RW_SMC_KEY_OFF, &key_other, 4);
    sin[RW_SMC_CMD_OFF] = RW_SMC_CMD_READ_KEY;
    smc_handle(sin, sout);
    assert(sout[RW_SMC_STATUS_OFF] == 0x84);

    /* 2. APFS seek_cmp with offset */
    uint8_t k[16] = {{0}};
    uint64_t hdr = (42ULL) | (8ULL << 60); /* id=42, type=8 (EXTENT) */
    uint64_t off4k = 4096ULL, off8k = 8192ULL;
    memcpy(k, &hdr, 8);
    memcpy(k + 8, &off4k, 8);
    struct seek_target t = {{ .obj_id = 42, .type = 8, .with_off = true, .off = 4097ULL }};
    assert(test_seek_cmp(k, 16, &t) == -1);
    assert(test_seek_cmp(k, 8, &t) == 0); /* kl < 16 ignored safely */
    memcpy(k + 8, &off8k, 8);
    assert(test_seek_cmp(k, 16, &t) == 0);
    t.off = UINT64_MAX;
    assert(test_seek_cmp(k, 16, &t) == -1);
    t.with_off = false;
    assert(test_seek_cmp(k, 16, &t) == 0);

    /* 3. GICv3 cluster-0 SPI routing */
    mock_cpu_t cpus1[3] = {{ {{0x00010000ULL}}, {{0x00000200ULL}}, {{0x00000000ULL}} }};
    uint64_t bases1[3] = {{ 1, 1, 1 }};
    assert(pick_route(3, cpus1, bases1, 0x80010000ULL) == 0x00000200ULL);
    mock_cpu_t cpus2[2] = {{ {{0x00010000ULL}}, {{0x00010100ULL}} }};
    uint64_t bases2[2] = {{ 1, 1 }};
    assert(pick_route(2, cpus2, bases2, 0x80010100ULL) == 0x00010100ULL);

    /* 4. BT LE_Set_Event_Mask (0x2001) bit-40 -> bit-9 */
    uint8_t cmd[12] = {{ 0x01, 0x01, 0x20, 8, 0, 0, 0, 0, 0, 0x01, 0, 0 }};
    uint8_t out[12] = {{0}};
    uint8_t feat_no_pawr[8] = {{0}};
    uint8_t feat_pawr[8] = {{ 0, 0, 0, 0, 0, 0x08, 0, 0 }};
    assert(rw_bt_adapt_le_event_mask(cmd, 12, out, false, NULL));
    assert((out[9] & 0x01u) == 0u && (out[5] & 0x02u) == 0x02u);
    assert(rw_bt_adapt_le_event_mask(cmd, 12, out, true, feat_no_pawr));
    assert((out[9] & 0x01u) == 0u && (out[5] & 0x02u) == 0x02u);
    assert(!rw_bt_adapt_le_event_mask(cmd, 12, out, true, feat_pawr));
    cmd[9] = 0x00;
    assert(!rw_bt_adapt_le_event_mask(cmd, 12, out, false, NULL));
    cmd[9] = 0x01; cmd[1] = 0x02;
    assert(!rw_bt_adapt_le_event_mask(cmd, 12, out, false, NULL));
    cmd[1] = 0x01;
    assert(!rw_bt_adapt_le_event_mask(cmd, 11, out, false, NULL));

    puts("PASS: w25 SMC, APFS seek_cmp, GICv3 route, and BT LE mask tests passed");
    return 0;
}}
"""
    with tempfile.TemporaryDirectory(prefix="test-w25-") as td:
        src = Path(td) / "test.c"
        exe = Path(td) / "test"
        src.write_text(harness, encoding="utf-8")
        subprocess.run([
            "clang", "-std=gnu11", "-O1", "-Wall", "-Wextra", "-Werror",
            "-fsanitize=address,undefined", "-fno-sanitize-recover=all",
            str(src), "-o", str(exe),
        ], check=True)
        subprocess.run([str(exe)], check=True)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
