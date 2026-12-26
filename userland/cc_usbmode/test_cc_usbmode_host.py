#!/usr/bin/env python3
"""Host dual-compiler (clang + gcc) strict ASan+LSan+UBSan (-Wall -Wextra -Werror)
verification suite for NX789J Control Center Apple USB Mode toggle (userland/cc_usbmode).
"""
from __future__ import annotations

import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile

DIR = Path(__file__).resolve().parent
CORE_H = DIR / "rw_usbmode_core.h"
CTL_C = DIR / "rw_usbctl.c"
SUP_M = DIR / "RedwoodCCUSBModeSupport.m"
MOD_M = DIR / "RedwoodUSBModeModule.m"
SELF_PATH = Path(__file__).resolve()


def strip_c_comments(src: str) -> str:
    s = re.sub(r"/\*.*?\*/", "", src, flags=re.S)
    return re.sub(r"//.*", "", s)


def find_compilers() -> list[tuple[str, str]]:
    out: list[tuple[str, str]] = []
    for label, cands in (
        ("clang", ("/usr/bin/clang-18", "/usr/bin/clang", "clang-18", "clang")),
        ("gcc", ("/usr/bin/gcc", "/usr/bin/gcc-13", "gcc", "gcc-13")),
    ):
        for cand in cands:
            found = shutil.which(cand)
            if found:
                out.append((label, found))
                break
    if not out:
        raise RuntimeError("No host C compiler (clang/gcc) found in PATH")
    return out


def compiler_supports_asan_ubsan(cc: str, tmp: Path) -> bool:
    probe_c = tmp / "asan_probe.c"
    probe_bin = tmp / "asan_probe"
    probe_c.write_text("int main(void) { return 0; }\n", encoding="utf-8")
    res = subprocess.run(
        [cc, "-fsanitize=address,undefined", "-fno-sanitize-recover=undefined", str(probe_c), "-o", str(probe_bin)],
        capture_output=True, text=True, check=False,
    )
    return res.returncode == 0


def test_static_invariants() -> None:
    for p in (CORE_H, CTL_C, SUP_M, MOD_M, SELF_PATH):
        assert p.is_file(), f"Missing file: {p}"
        assert b"\r" not in p.read_bytes(), f"CR byte in {p}"

    core_nc = strip_c_comments(CORE_H.read_text(encoding="utf-8"))
    ctl_nc = strip_c_comments(CTL_C.read_text(encoding="utf-8"))
    sup_nc = strip_c_comments(SUP_M.read_text(encoding="utf-8"))
    mod_nc = strip_c_comments(MOD_M.read_text(encoding="utf-8"))
    assert not re.search(r"\b(float|double)\b", core_nc), "FP_ARITH in rw_usbmode_core.h"
    assert not re.search(r"\b(float|double)\b", ctl_nc), "FP_ARITH in rw_usbctl.c"
    assert "PrivateFrameworks" not in sup_nc, "PrivateFrameworks in RedwoodCCUSBModeSupport.m"
    assert "PrivateFrameworks" not in ctl_nc, "PrivateFrameworks in rw_usbctl.c"
    assert "NSTimer" not in SUP_M.read_text(encoding="utf-8")
    assert "dispatch_source_set_timer" not in SUP_M.read_text(encoding="utf-8")
    assert "RW_USBMODE_SYSCTL_APPLE_NCM" in core_nc
    assert "RW_USBMODE_NCM_DISABLE_PATH" in core_nc
    assert "rw_usbmode_execute_apply_plan" in mod_nc
    assert "rw_usbmode_execute_apply_plan" in ctl_nc
    assert "RW_USBMODE_NCM_DISABLE_PATH" in mod_nc
    assert "RW_USBMODE_NCM_DISABLE_PATH" in ctl_nc
    print("  [1/2] Static LF=0, FP_ARITH=0, 0 PrivateFrameworks, 0 timers in Support dylib, shared NCM plan PASS")


TEST_C = r"""
#include <assert.h>
#include <errno.h>
#include <stdio.h>
#include <string.h>
#include "rw_usbmode_core.h"

typedef struct {
    char   names[8][64];
    int    vals[8];
    size_t count;
    int    err_for_ncm;
    int    err_for_mode;
} mock_sysctl_ctx_t;

static int mock_sysctl_set(const char *name, int val, void *ctx) {
    mock_sysctl_ctx_t *m = (mock_sysctl_ctx_t *)ctx;
    assert(m != NULL && m->count < 8u);
    snprintf(m->names[m->count], sizeof(m->names[m->count]), "%s", name);
    m->vals[m->count] = val;
    m->count++;
    if (strcmp(name, RW_USBMODE_SYSCTL_APPLE_NCM) == 0 && m->err_for_ncm != 0) {
        return m->err_for_ncm;
    }
    if (strcmp(name, RW_USBMODE_SYSCTL_MODE) == 0 && m->err_for_mode != 0) {
        return m->err_for_mode;
    }
    return 0;
}

int main(void) {
    rw_usbmode_telemetry_t t;
    char buf[256];

    /* 1. Wave-7 stats with owner= and without apple_ncm= */
    const char *w7 = "mode=1 apple=1 en=1 act=1 open=1 host=1 mps=512 gen=3 "
                     "rx_ring=0 tx_ring=0 rx_bytes=1024 tx_bytes=2048 resets=1 drops=0 owner=424";
    assert(rw_usbmode_parse_stats(w7, &t) == true);
    assert(t.valid && t.mode == 1u && t.apple_mode && t.enabled && t.active);
    assert(t.open_count == 1 && t.host_notified == 1 && t.owner_pid == 424 && t.apple_ncm == -1);
    assert(t.max_packet == 512u && t.generation == 3u && t.rx_bytes == 1024u && t.tx_bytes == 2048u);

    /* Wave-7+ stats with explicit apple_ncm=1 */
    const char *w7_ncm = "mode=1 apple=1 en=1 act=1 open=1 host=1 mps=512 gen=3 owner=424 apple_ncm=1";
    assert(rw_usbmode_parse_stats(w7_ncm, &t) == true);
    assert(t.valid && t.apple_ncm == 1);

    rw_usbmode_format_compact_value(&t, true, buf, sizeof(buf));
    assert(strcmp(buf, "Apple (Mac已连)") == 0);
    rw_usbmode_format_compact_value(&t, false, buf, sizeof(buf));
    assert(strcmp(buf, "Apple (Linked)") == 0);
    rw_usbmode_format_expanded_subtitle(&t, true, buf, sizeof(buf));
    assert(strstr(buf, "Apple USB (05AC:12A8)") != NULL && strstr(buf, "Mac 已连接") != NULL);

    /* 2. Wave-5/6 stats without owner= */
    const char *w5 = "mode=0 apple=0 en=1 act=1 open=1 host=0 mps=512 gen=1 "
                     "rx_ring=0 tx_ring=0 rx_bytes=0 tx_bytes=0 resets=0 drops=0";
    assert(rw_usbmode_parse_stats(w5, &t) == true);
    assert(t.valid && t.mode == 0u && !t.apple_mode && t.open_count == 1 && t.host_notified == 0);
    assert(t.owner_pid == -1 && t.apple_ncm == -1);
    rw_usbmode_format_compact_value(&t, true, buf, sizeof(buf));
    assert(strcmp(buf, "调试模式") == 0);
    rw_usbmode_format_expanded_subtitle(&t, false, buf, sizeof(buf));
    assert(strstr(buf, "COM3/COM4") != NULL && strstr(buf, "usbmuxd active") != NULL);

    /* 3. Apple mode with usbmuxd stopped */
    assert(rw_usbmode_parse_stats("mode=1 apple=1 en=1 act=1 open=0 host=0", &t) == true);
    rw_usbmode_format_compact_value(&t, false, buf, sizeof(buf));
    assert(strcmp(buf, "Apple (No Mux)") == 0);

    /* 4. Malformed / truncated inputs */
    assert(rw_usbmode_parse_stats(NULL, &t) == false);
    assert(rw_usbmode_parse_stats("", &t) == false);
    assert(rw_usbmode_parse_stats("garbage=123 bad_tok", &t) == false);
    assert(rw_usbmode_parse_stats("mode=+1 apple=abc", &t) == false);
    rw_usbmode_format_compact_value(NULL, false, buf, sizeof(buf));
    assert(strcmp(buf, "Unavailable") == 0);

    /* 5. CLI arg validator: ONLY apple / debug allowed (never persist-on!) */
    int m = -1;
    assert(rw_usbmode_parse_cli_arg("apple", &m) == true && m == 1);
    assert(rw_usbmode_parse_cli_arg("debug", &m) == true && m == 0);
    assert(rw_usbmode_parse_cli_arg("persist-on", &m) == false);
    assert(rw_usbmode_parse_cli_arg("persist-off", &m) == false);
    assert(rw_usbmode_parse_cli_arg("status", &m) == false);
    assert(rw_usbmode_parse_cli_arg("", &m) == false);
    assert(rw_usbmode_parse_cli_arg(NULL, &m) == false);
    assert(rw_usbmode_parse_cli_arg("1", &m) == false);

    /* 6. Apple NCM decision, kill-switch, and ignorable/perm errno helpers */
    assert(rw_usbmode_should_enable_apple_ncm(true, false) == true);
    assert(rw_usbmode_should_enable_apple_ncm(true, true) == false);
    assert(rw_usbmode_should_enable_apple_ncm(false, false) == false);
    assert(rw_usbmode_should_enable_apple_ncm(false, true) == false);

    assert(rw_usbmode_is_ncm_sysctl_ignorable_errno(ENOENT) == true);
    assert(rw_usbmode_is_ncm_sysctl_ignorable_errno(0) == false);
    assert(rw_usbmode_is_ncm_sysctl_ignorable_errno(EPERM) == false);
    assert(rw_usbmode_is_ncm_sysctl_ignorable_errno(EACCES) == false);
    assert(rw_usbmode_is_ncm_sysctl_ignorable_errno(EINVAL) == false);

    assert(rw_usbmode_is_perm_errno(EPERM) == true);
    assert(rw_usbmode_is_perm_errno(EACCES) == true);
    assert(rw_usbmode_is_perm_errno(ENOENT) == false);
    assert(rw_usbmode_is_perm_errno(0) == false);

    /* 7. Apply plan ordering & execution (Apple NCM before mode=1; Debug mode=0 before NCM=0) */
    rw_usbmode_sysctl_step_t steps[2];
    assert(rw_usbmode_build_apply_plan(true, false, NULL) == 0u);
    assert(rw_usbmode_build_apply_plan(true, false, steps) == 2u);
    assert(strcmp(steps[0].name, RW_USBMODE_SYSCTL_APPLE_NCM) == 0 && steps[0].value == 1 && steps[0].ignore_enoent);
    assert(strcmp(steps[1].name, RW_USBMODE_SYSCTL_MODE) == 0 && steps[1].value == 1 && !steps[1].ignore_enoent);

    mock_sysctl_ctx_t ctx;
    const char *failed = NULL;

    /* 7a. Apple mode, kill-switch absent */
    memset(&ctx, 0, sizeof(ctx));
    assert(rw_usbmode_execute_apply_plan(true, false, mock_sysctl_set, &ctx, &failed) == 0);
    assert(failed == NULL && ctx.count == 2u);
    assert(strcmp(ctx.names[0], RW_USBMODE_SYSCTL_APPLE_NCM) == 0 && ctx.vals[0] == 1);
    assert(strcmp(ctx.names[1], RW_USBMODE_SYSCTL_MODE) == 0 && ctx.vals[1] == 1);

    /* 7b. Apple mode, kill-switch present (/var/jb/.usb_apple_ncm_disabled) */
    memset(&ctx, 0, sizeof(ctx));
    assert(rw_usbmode_execute_apply_plan(true, true, mock_sysctl_set, &ctx, &failed) == 0);
    assert(failed == NULL && ctx.count == 2u);
    assert(strcmp(ctx.names[0], RW_USBMODE_SYSCTL_APPLE_NCM) == 0 && ctx.vals[0] == 0);
    assert(strcmp(ctx.names[1], RW_USBMODE_SYSCTL_MODE) == 0 && ctx.vals[1] == 1);

    /* 7c. Apple mode on older kernel lacking hw.nx789j_usb_apple_ncm (ENOENT ignored) */
    memset(&ctx, 0, sizeof(ctx));
    ctx.err_for_ncm = ENOENT;
    assert(rw_usbmode_execute_apply_plan(true, false, mock_sysctl_set, &ctx, &failed) == 0);
    assert(failed == NULL && ctx.count == 2u);
    assert(strcmp(ctx.names[1], RW_USBMODE_SYSCTL_MODE) == 0 && ctx.vals[1] == 1);

    /* 7d. Apple mode when apple_ncm fails EPERM -> aborts before mode=1 so helper sets both */
    memset(&ctx, 0, sizeof(ctx));
    ctx.err_for_ncm = EPERM;
    assert(rw_usbmode_execute_apply_plan(true, false, mock_sysctl_set, &ctx, &failed) == EPERM);
    assert(failed != NULL && strcmp(failed, RW_USBMODE_SYSCTL_APPLE_NCM) == 0 && ctx.count == 1u);

    /* 7e. Apple mode when NCM succeeds (or ENOENT) and usb_mode fails EACCES -> reports usb_mode */
    memset(&ctx, 0, sizeof(ctx));
    ctx.err_for_ncm = ENOENT;
    ctx.err_for_mode = EACCES;
    assert(rw_usbmode_execute_apply_plan(true, false, mock_sysctl_set, &ctx, &failed) == EACCES);
    assert(failed != NULL && strcmp(failed, RW_USBMODE_SYSCTL_MODE) == 0 && ctx.count == 2u);

    /* 7f. Debug mode resets mode=0 first, then apple_ncm=0 (ignoring ENOENT) */
    memset(&ctx, 0, sizeof(ctx));
    ctx.err_for_ncm = ENOENT;
    assert(rw_usbmode_execute_apply_plan(false, false, mock_sysctl_set, &ctx, &failed) == 0);
    assert(failed == NULL && ctx.count == 2u);
    assert(strcmp(ctx.names[0], RW_USBMODE_SYSCTL_MODE) == 0 && ctx.vals[0] == 0);
    assert(strcmp(ctx.names[1], RW_USBMODE_SYSCTL_APPLE_NCM) == 0 && ctx.vals[1] == 0);

    /* 7g. Debug mode when mode=0 succeeds and apple_ncm returns EPERM -> triggers helper fallback */
    memset(&ctx, 0, sizeof(ctx));
    ctx.err_for_ncm = EPERM;
    assert(rw_usbmode_execute_apply_plan(false, false, mock_sysctl_set, &ctx, &failed) == EPERM);
    assert(failed != NULL && strcmp(failed, RW_USBMODE_SYSCTL_APPLE_NCM) == 0 && ctx.count == 2u);

    assert(rw_usbmode_execute_apply_plan(true, false, NULL, NULL, &failed) == EINVAL);

    /* 8. rw-usbctl status formatting (with and without apple_ncm) */
    rw_usbmode_format_ctl_status(1, 1, "mode=1 apple=1", buf, sizeof(buf));
    assert(strcmp(buf, "mode=apple (1) apple_ncm=1\nmode=1 apple=1\n") == 0);
    rw_usbmode_format_ctl_status(0, 0, NULL, buf, sizeof(buf));
    assert(strcmp(buf, "mode=debug (0) apple_ncm=0\nunavailable\n") == 0);
    rw_usbmode_format_ctl_status(1, -1, "legacy", buf, sizeof(buf));
    assert(strcmp(buf, "mode=apple (1)\nlegacy\n") == 0);

    printf("ALL_CC_USBMODE_HOST_TESTS_PASSED\n");
    return 0;
}
"""


def main() -> int:
    print("=== Host Suite: Control Center USB Mode Module ===")
    test_static_invariants()
    compilers = find_compilers()
    with tempfile.TemporaryDirectory(prefix="nx789j_cc_usbmode_") as td:
        tmp = Path(td)
        cpath = tmp / "test_cc_usbmode.c"
        cpath.write_text(TEST_C, encoding="utf-8")
        env = dict(os.environ)
        env["ASAN_OPTIONS"] = "detect_leaks=1:halt_on_error=1:abort_on_error=1"
        env["UBSAN_OPTIONS"] = "print_stacktrace=1:halt_on_error=1"
        sanitized = 0
        for label, cc in compilers:
            use_san = compiler_supports_asan_ubsan(cc, tmp)
            opt = "-O1" if use_san else "-O2"
            san = (
                ["-fsanitize=address,undefined", "-fno-sanitize-recover=undefined", "-fno-omit-frame-pointer"]
                if use_san else []
            )
            bin_p = tmp / f"test_{label}"
            subprocess.run(
                [cc, "-std=c11", opt, "-g", "-Wall", "-Wextra", "-Werror", *san, f"-I{DIR}", str(cpath), "-o", str(bin_p)],
                check=True,
            )
            res = subprocess.run([str(bin_p)], env=env, capture_output=True, text=True, check=False)
            if res.returncode != 0 or "ALL_CC_USBMODE_HOST_TESTS_PASSED" not in res.stdout:
                raise SystemExit(f"Host test failed ({label}): rc={res.returncode}\n{res.stdout}\n{res.stderr}")
            if use_san:
                sanitized += 1
                print(f"  [2/2] ASan+LSan+UBSan -Wall -Wextra -Werror ({label}: {cc}) PASS")
            else:
                print(f"  [2/2] Strict -O2 -Wall -Wextra -Werror ({label}: {cc}) PASS")
        assert sanitized >= 1, "Expected at least one compiler with ASan+UBSan support!"
    print("ALL_CC_USBMODE_HOST_TESTS_OK")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
