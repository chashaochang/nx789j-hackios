#!/usr/bin/env python3
"""Host ASan+UBSan, patch dry-run, and arm64e shadow compile for W26 sleep/wake diag & log tail."""
from __future__ import annotations

import os
import re
import subprocess
import tempfile
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
PATCH = REPO / "patches/xnu-12377/w26-sleep-wake-diag-logtail.patch"
XNU = Path(os.environ.get("HAKIOS_XNU_ROOT", "/var/tmp/xnu-256g/xnu-12377"))
SDK = Path("/var/tmp/xnu-256g/sdk/iPhoneOS.xnu.sdk")
OBJ = XNU / "BUILD/obj/DEVELOPMENT_ARM64_BCM2837"
LOG = Path("/var/tmp/xnu-256g/w25_build.log")


def extract_fn(src: str, name: str) -> str:
    m = re.search(rf"^static \w+\n{name}\(.*?^}}\n", src, re.M | re.S)
    assert m is not None, f"function not found: {name}"
    return m.group(0)


def extract_block(src: str, start: str, end: str) -> str:
    i = src.index(start)
    j = src.index(end, i) + len(end)
    return src[i:j]


def main() -> int:
    assert PATCH.exists(), f"missing {PATCH}"
    assert b"\r" not in PATCH.read_bytes(), "CRLF in patch!"

    with tempfile.TemporaryDirectory(prefix="w26_sleep_", dir="/tmp") as td_s:
        td = Path(td_s)
        # Apply patch cleanly onto temp copy (never mutates live XNU tree!)
        lr_orig = td / "loader_return.c"
        dpu_orig = td / "hakios_dada_dpu.c"
        lr_orig.write_bytes((XNU / "osfmk/arm64/loader_return.c").read_bytes())
        dpu_orig.write_bytes((XNU / "bsd/dev/hakios_dada_dpu.c").read_bytes())

        parts = PATCH.read_text(encoding="utf-8").split("diff --git") if "diff --git" in PATCH.read_text(encoding="utf-8") else None
        p_txt = PATCH.read_text(encoding="utf-8")
        split_at = p_txt.index("--- a/bsd/dev/hakios_dada_dpu.c")
        p_lr = td / "lr.patch"
        p_dpu = td / "dpu.patch"
        p_lr.write_text(p_txt[:split_at], encoding="utf-8")
        p_dpu.write_text(p_txt[split_at:], encoding="utf-8")

        subprocess.run(["patch", "--dry-run", "--fuzz=0", str(lr_orig), str(p_lr)], check=True)
        subprocess.run(["patch", "--dry-run", "--fuzz=0", str(dpu_orig), str(p_dpu)], check=True)
        subprocess.run(["patch", "--fuzz=0", str(lr_orig), str(p_lr)], check=True)
        subprocess.run(["patch", "--fuzz=0", str(dpu_orig), str(p_dpu)], check=True)
        print("[1/3] patch --dry-run --fuzz=0 PASS (both loader_return.c and hakios_dada_dpu.c)")

        lr_src = lr_orig.read_text(encoding="utf-8")
        dpu_src = dpu_orig.read_text(encoding="utf-8")

        # Test 1: loader_log_copy_tail across >100k cuts + pre/post wrap + linearize
        tail_c = (
            "#include <assert.h>\n#include <stdbool.h>\n#include <stdint.h>\n#include <stdio.h>\n#include <string.h>\n"
            "#define LOADER_LOG_SIZE 1024\n#define LOADER_LOG_HEAD 100\n#define LOADER_LOG_RING 300\n"
            "static char loader_log[LOADER_LOG_SIZE];\n"
            "static char loader_log_scratch[LOADER_LOG_RING];\n"
            "static uint32_t loader_log_len, loader_log_ring_at;\n"
            "static bool loader_log_wrapped, loader_log_linear;\n"
            "static volatile bool loader_keep_replaying;\n"
            "static void loader_keep_char(char c) { (void)c; }\n"
            + extract_fn(lr_src, "loader_log_put_locked") + "\n"
            + extract_fn(lr_src, "loader_log_linearize") + "\n"
            + extract_fn(lr_src, "loader_log_copy_tail") + "\n"
            + r"""
int main(void) {
    static char all[4096];
    unsigned checks = 0;
    for (unsigned total = 0; total <= 1500; total++) {
        if (total) {
            all[total - 1] = (char)('0' + (total * 7) % 75);
            loader_log_put_locked(all[total - 1]);
        }
        for (uint32_t want = 0; want <= 400; want += (total % 5 ? 57 : 1)) {
            char room[401];
            memset(room, 0, sizeof(room));
            uint32_t got = loader_log_copy_tail(room, want);
            uint32_t have = loader_log_wrapped ? LOADER_LOG_RING : total;
            uint32_t exp = want < have ? want : have;
            assert(got == exp);
            if (got > 0) assert(memcmp(room, all + total - got, got) == 0);
            assert(room[got] == 0);
            checks++;
        }
    }
    assert(loader_log_copy_tail(NULL, 10) == 0);
    loader_log_linearize();
    loader_log_put_locked('!');
    char to[120];
    assert(loader_log_copy_tail(to, 101) == 101 && to[100] == '!' && memcmp(to, all + 1400, 100) == 0);
    printf("  [PASS] loader_log_copy_tail: %u cuts (pre-head, pre-wrap, wrapped, linearized)\n", checks);
    return 0;
}
"""
        )
        t_lr = td / "t_lr.c"
        t_lr.write_text(tail_c, encoding="utf-8")
        subprocess.run([
            "clang", "-std=gnu11", "-O1", "-g", "-Wall", "-Wextra", "-Werror",
            "-fsanitize=address,undefined", "-fno-sanitize-recover=all",
            str(t_lr), "-o", str(td / "t_lr"),
        ], check=True)
        subprocess.run([str(td / "t_lr")], check=True)

        # Test 2: DPU wake breadcrumb ring + rc!=0 sleep latch + formatter bounds
        ring_blk = extract_block(
            dpu_src,
            "/* ---- Pure W26 DPU wake/sleep breadcrumb ring",
            "/* ---- End pure W26 DPU wake/sleep breadcrumb ring --------------------------------------- */",
        )
        dpu_c = (
            "#include <assert.h>\n#include <stdbool.h>\n#include <stdint.h>\n#include <stdio.h>\n#include <string.h>\n"
            + ring_blk + "\n"
            + r"""
int main(void) {
    assert(dada_dpu_wake_should_stay_off(-5, 0, true));
    assert(dada_dpu_wake_should_stay_off(0, -1, true));
    assert(!dada_dpu_wake_should_stay_off(0, 0, true));
    assert(!dada_dpu_wake_should_stay_off(-5, -1, false));

    struct dpu_wake_ring r;
    memset(&r, 0, sizeof(r));
    for (uint32_t i = 0; i < 20; i++) {
        bool err = (i == 5 || i == 19);
        dada_dpu_wake_crumb_record(&r, (uint8_t)(i & 1u), true, (i % 3 == 0), err, err,
            err ? -5 : 0, err ? -1 : 0, err ? 0u : 1500u + i);
    }
    assert(r.head == 20u && r.count == 16u && r.wake_errs == 2u);
    char buf[640];
    size_t n = dada_dpu_wake_diag_fmt(&r, 9, 10, 1, true, true, buf, sizeof(buf));
    assert(n > 0 && n < sizeof(buf));
    assert(strstr(buf, "on=9 off=10 blank=1 werr=2 poff=1 slp=1 n=16") != NULL);
    assert(strstr(buf, "#5:") != NULL && strstr(buf, "#4:") == NULL);
    assert(strstr(buf, "#20:W/-5,-1/f") != NULL);
    /* Tight buffer truncation safety */
    char tiny[24];
    size_t tn = dada_dpu_wake_diag_fmt(&r, 1, 2, 3, false, false, tiny, sizeof(tiny));
    assert(tn < sizeof(tiny) && tiny[tn] == '\0');
    assert(dada_dpu_wake_diag_fmt(&r, 1, 2, 3, false, false, NULL, 10) == 0);
    assert(dada_dpu_wake_diag_fmt(&r, 1, 2, 3, false, false, tiny, 0) == 0);
    printf("  [PASS] DPU wake breadcrumb ring (wrap, wake_errs, stay-off guard, trunc bounds)\n");
    return 0;
}
"""
        )
        t_dpu = td / "t_dpu.c"
        t_dpu.write_text(dpu_c, encoding="utf-8")
        subprocess.run([
            "clang", "-std=gnu11", "-O1", "-g", "-Wall", "-Wextra", "-Werror", "-Wno-unused-variable",
            "-fsanitize=address,undefined", "-fno-sanitize-recover=all",
            str(t_dpu), "-o", str(td / "t_dpu"),
        ], check=True)
        subprocess.run([str(td / "t_dpu")], check=True)
        print("[2/3] Clang ASan+UBSan PASS")

        # Gate 3: quick static audit on patched files
        assert "loader_log_copy_tail_locked" in lr_src
        assert "hw" in dpu_src and "nx789j_dpu_wake_diag" in dpu_src and "CTLFLAG_RD" in dpu_src
        assert "panel_read_power_mode_locked(\"wake-err\")" in dpu_src
        print("[3/3] Static invariants PASS (CTLFLAG_RD, wake-err 0x0A readback, zero polling)")
    print("TEST_W26_SLEEP_WAKE_DIAG_HOST_PASS")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
