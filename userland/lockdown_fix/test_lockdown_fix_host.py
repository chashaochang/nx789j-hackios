#!/usr/bin/env python3
"""Host ASan+UBSan unit & stress tests for rw_lockdown_fix_core.h."""

import os
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent

C_TEST_SOURCE = r"""
#if !defined(__APPLE__)
#define _POSIX_C_SOURCE 200809L
#endif

#include <assert.h>
#include <errno.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#include "rw_lockdown_fix_core.h"

#if defined(__APPLE__)
typedef struct {
    pthread_mutex_t mtx;
    pthread_cond_t cv;
    unsigned int count;
    unsigned int trip;
    unsigned int gen;
} rw_barrier_t;

static int rw_barrier_init(rw_barrier_t *b, const void *attr, unsigned int count) {
    (void)attr;
    b->count = 0;
    b->trip = count;
    b->gen = 0;
    int rc = pthread_mutex_init(&b->mtx, NULL);
    if (rc != 0) return rc;
    return pthread_cond_init(&b->cv, NULL);
}

static int rw_barrier_wait(rw_barrier_t *b) {
    pthread_mutex_lock(&b->mtx);
    unsigned int g = b->gen;
    if (++b->count >= b->trip) {
        b->count = 0;
        b->gen++;
        pthread_cond_broadcast(&b->cv);
        pthread_mutex_unlock(&b->mtx);
        return 1;
    }
    while (g == b->gen) {
        pthread_cond_wait(&b->cv, &b->mtx);
    }
    pthread_mutex_unlock(&b->mtx);
    return 0;
}

static int rw_barrier_destroy(rw_barrier_t *b) {
    pthread_cond_destroy(&b->cv);
    return pthread_mutex_destroy(&b->mtx);
}
#else
typedef pthread_barrier_t rw_barrier_t;
#define rw_barrier_init pthread_barrier_init
#define rw_barrier_wait pthread_barrier_wait
#define rw_barrier_destroy pthread_barrier_destroy
#endif

static void test_process_filter(void) {
    assert(rw_ld_is_target_process("lockdownd") == true);
    assert(rw_ld_is_target_process(NULL) == false);
    assert(rw_ld_is_target_process("") == false);
    assert(rw_ld_is_target_process("Lockdownd") == false);
    assert(rw_ld_is_target_process("lockdownd2") == false);
    assert(rw_ld_is_target_process("/usr/libexec/lockdownd") == false);
    assert(rw_ld_is_target_process("mobileactivationd") == false);
    assert(rw_ld_is_target_process("rapportd") == false);
    assert(rw_ld_is_target_process("SpringBoard") == false);

    assert(rw_ld_classify_process("lockdownd") == RW_LD_ROLE_LOCKDOWND);
    assert(rw_ld_classify_process("remotepairingdeviced") == RW_LD_ROLE_REMOTEPAIRING);
    assert(rw_ld_classify_process("amfid") == RW_LD_ROLE_AMFID);
    assert(rw_ld_classify_process("mobile_storage_proxy") == RW_LD_ROLE_STORAGE_PROXY);
    assert(rw_ld_classify_process("remoted") == RW_LD_ROLE_REMOTED);
    assert(rw_ld_classify_process("SpringBoard") == RW_LD_ROLE_NONE);
    assert(rw_ld_classify_process(NULL) == RW_LD_ROLE_NONE);
}

static void write_exact(const char *path, size_t nbytes, mode_t mode) {
    int fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, mode);
    assert(fd >= 0);
    if (nbytes > 0) {
        char *buf = malloc(nbytes);
        assert(buf != NULL);
        memset(buf, '1', nbytes);
        ssize_t w = write(fd, buf, nbytes);
        assert(w == (ssize_t)nbytes);
        free(buf);
    }
    assert(fchmod(fd, mode) == 0);
    close(fd);
}

static void test_flag_files(const char *tmpdir) {
    uid_t my_uid = getuid();
    char p_missing[512];
    char p_empty[512];
    char p_256[512];
    char p_257[512];
    char p_gwrite[512];
    char p_owrite[512];
    char p_symlink[512];
    char p_dir[512];

    snprintf(p_missing, sizeof(p_missing), "%s/missing", tmpdir);
    snprintf(p_empty, sizeof(p_empty), "%s/empty", tmpdir);
    snprintf(p_256, sizeof(p_256), "%s/f256", tmpdir);
    snprintf(p_257, sizeof(p_257), "%s/f257", tmpdir);
    snprintf(p_gwrite, sizeof(p_gwrite), "%s/gwrite", tmpdir);
    snprintf(p_owrite, sizeof(p_owrite), "%s/owrite", tmpdir);
    snprintf(p_symlink, sizeof(p_symlink), "%s/symlink", tmpdir);
    snprintf(p_dir, sizeof(p_dir), "%s/subdir", tmpdir);

    assert(rw_ld_check_flag_file_uid(NULL, my_uid) == false);
    assert(rw_ld_check_flag_file_uid("", my_uid) == false);
    assert(rw_ld_check_flag_file_uid(p_missing, my_uid) == false);

    write_exact(p_empty, 0, 0644);
    assert(rw_ld_check_flag_file_uid(p_empty, my_uid) == true);
    assert(rw_ld_check_flag_file_uid(p_empty, my_uid + 1u) == false);

    write_exact(p_256, 256, 0600);
    assert(rw_ld_check_flag_file_uid(p_256, my_uid) == true);

    write_exact(p_257, 257, 0600);
    assert(rw_ld_check_flag_file_uid(p_257, my_uid) == false);

    write_exact(p_gwrite, 4, 0664);
    assert(rw_ld_check_flag_file_uid(p_gwrite, my_uid) == false);

    write_exact(p_owrite, 4, 0646);
    assert(rw_ld_check_flag_file_uid(p_owrite, my_uid) == false);

    assert(symlink(p_empty, p_symlink) == 0);
    assert(rw_ld_check_flag_file_uid(p_symlink, my_uid) == false);

    assert(mkdir(p_dir, 0755) == 0);
    assert(rw_ld_check_flag_file_uid(p_dir, my_uid) == false);
}

static void test_mg_classification(void) {
    int32_t val = -1;

    /* Normal active state */
    assert(rw_ld_classify_mg_key("MobileDeviceMinimumVersion") == RW_LD_MG_RETURN_NULL);
    assert(rw_ld_classify_mg_key("kMGQMobileDeviceMinimumVersion") == RW_LD_MG_RETURN_NULL);
    assert(rw_ld_classify_mg_key("ChipID") == RW_LD_MG_CHIP_ID);
    assert(rw_ld_classify_mg_key("kMGQChipID") == RW_LD_MG_CHIP_ID);
    assert(rw_ld_classify_mg_key("BoardId") == RW_LD_MG_BOARD_ID);
    assert(rw_ld_classify_mg_key("kMGQBoardId") == RW_LD_MG_BOARD_ID);
    assert(rw_ld_classify_mg_key("SecurityDomain") == RW_LD_MG_SEC_DOMAIN);
    assert(rw_ld_classify_mg_key("kMGQSecurityDomain") == RW_LD_MG_SEC_DOMAIN);

    /* Critical USB iSerialNumber / identity passthrough invariants */
    const char *passthrough_keys[] = {
        NULL, "", "UniqueDeviceIDData",
        "UniqueChipID", "ProductType", "HardwareModel", "SerialNumber",
        "ChipID2", "BoardID", "securityDomain"
    };
    for (size_t i = 0; i < sizeof(passthrough_keys) / sizeof(passthrough_keys[0]); i++) {
        assert(rw_ld_classify_mg_key(passthrough_keys[i]) == RW_LD_MG_PASSTHROUGH);
        assert(rw_ld_effective_mg_action(passthrough_keys[i], false, false, &val) == RW_LD_MG_PASSTHROUGH);
        assert(rw_ld_effective_mg_action(passthrough_keys[i], false, true, &val) == RW_LD_MG_PASSTHROUGH);
        assert(rw_ld_effective_mg_action(passthrough_keys[i], true, false, &val) == RW_LD_MG_PASSTHROUGH);
    }

    assert(rw_ld_classify_mg_key("UniqueDeviceID") == RW_LD_MG_REWRITE_UDID);
    assert(rw_ld_effective_mg_action_ex("UniqueDeviceID", false, false, false, &val) == RW_LD_MG_REWRITE_UDID);
    assert(rw_ld_effective_mg_action_ex("UniqueDeviceID", false, false, true, &val) == RW_LD_MG_PASSTHROUGH);
    assert(rw_ld_effective_mg_action_ex("UniqueDeviceID", false, true, false, &val) == RW_LD_MG_PASSTHROUGH);
    assert(rw_ld_effective_mg_action_ex("UniqueDeviceID", true, false, false, &val) == RW_LD_MG_PASSTHROUGH);

    char out_udid[64];
    assert(rw_ld_rewrite_canonical_udid("00008015-000524457300012E", false, out_udid, sizeof(out_udid)) == true);
    assert(strcmp(out_udid, "00008150-000524457300012E") == 0);
    assert(rw_ld_rewrite_canonical_udid("000080150000052445730001", false, out_udid, sizeof(out_udid)) == true);
    assert(strcmp(out_udid, "000081500000052445730001") == 0);
    assert(rw_ld_rewrite_canonical_udid("00008015-000524457300012E", true, out_udid, sizeof(out_udid)) == false);
    assert(rw_ld_rewrite_canonical_udid("00008150-000524457300012E", false, out_udid, sizeof(out_udid)) == false);
    assert(rw_ld_rewrite_canonical_udid("00008015-NOTHEX", false, out_udid, sizeof(out_udid)) == false);

    int err = -1;
    size_t sz = 0;
    assert(rw_ld_handle_devmode_sysctl("kern.ostype", NULL, &sz, NULL, 0, true, &err) == false);
    assert(rw_ld_handle_devmode_sysctl("security.mac.amfi.developer_mode_status", NULL, &sz, NULL, 0, true, &err) == true);
    assert(err == 0 && sz == 8u);
    int64_t v64 = -1;
    sz = sizeof(v64);
    assert(rw_ld_handle_devmode_sysctl("security.mac.amfi.developer_mode_status", &v64, &sz, NULL, 0, true, &err) == true);
    assert(err == 0 && sz == 8u && v64 == 1);
    assert(rw_ld_handle_devmode_sysctl("security.mac.amfi.developer_mode_status", &v64, &sz, NULL, 0, false, &err) == true);
    assert(err == 0 && sz == 8u && v64 == 0);
    int32_t v32 = -1;
    sz = sizeof(v32);
    assert(rw_ld_handle_devmode_sysctl("security.mac.amfi.developer_mode_resolved", &v32, &sz, NULL, 0, false, &err) == true);
    assert(err == 0 && sz == 4u && v32 == 1);
    sz = 2u;
    assert(rw_ld_handle_devmode_sysctl("security.mac.amfi.developer_mode_status", &v32, &sz, NULL, 0, true, &err) == true);
    assert(err == ENOMEM);
    int64_t wval = 0;
    sz = sizeof(v64);
    assert(rw_ld_handle_devmode_sysctl("security.mac.amfi.developer_mode_status", &v64, &sz, &wval, sizeof(wval), true, &err) == true);
    assert(err == EPERM);

    assert(rw_ld_effective_mg_action("MobileDeviceMinimumVersion", false, false, &val) == RW_LD_MG_RETURN_NULL);
    assert(rw_ld_effective_mg_action("k+KTni1jrwErpcDMEnn3aw", false, false, &val) == RW_LD_MG_RETURN_NULL);
    assert(rw_ld_effective_mg_action("ChipID", false, false, &val) == RW_LD_MG_CHIP_ID);
    assert(val == 0x8150);
    assert(rw_ld_effective_mg_action("566JrJVMlDfnslGpwUzNlQ", false, false, &val) == RW_LD_MG_CHIP_ID);
    assert(val == 0x8150);
    assert(rw_ld_effective_mg_action("BoardId", false, false, &val) == RW_LD_MG_BOARD_ID);
    assert(val == 0x0C);
    assert(rw_ld_effective_mg_action("0uthiXrHZ212KvcJizKHEw", false, false, &val) == RW_LD_MG_BOARD_ID);
    assert(val == 0x0C);
    assert(rw_ld_effective_mg_action("SecurityDomain", false, false, &val) == RW_LD_MG_SEC_DOMAIN);
    assert(val == 1);
    assert(rw_ld_effective_mg_action("wu9wv8HhpA95iHT4Yyez7A", false, false, &val) == RW_LD_MG_SEC_DOMAIN);
    assert(val == 1);
    assert(rw_ld_effective_mg_action_ex("re6Zb+zwFKJNlkQTUeT+/w", false, false, false, &val) == RW_LD_MG_REWRITE_UDID);
    assert(rw_ld_effective_mg_action_ex("re6Zb+zwFKJNlkQTUeT+/w", false, false, true, &val) == RW_LD_MG_PASSTHROUGH);
    assert(rw_ld_effective_mg_action_ex("re6Zb+zwFKJNlkQTUeT+/w", false, true, false, &val) == RW_LD_MG_PASSTHROUGH);

    /* lockdown_mg_passthrough keeps MobileDeviceMinimumVersion -> NULL, restores ChipID/BoardId/SecurityDomain */
    assert(rw_ld_effective_mg_action("MobileDeviceMinimumVersion", false, true, &val) == RW_LD_MG_RETURN_NULL);
    assert(rw_ld_effective_mg_action("kMGQMobileDeviceMinimumVersion", false, true, &val) == RW_LD_MG_RETURN_NULL);
    assert(rw_ld_effective_mg_action("ChipID", false, true, &val) == RW_LD_MG_PASSTHROUGH);
    assert(rw_ld_effective_mg_action("BoardId", false, true, &val) == RW_LD_MG_PASSTHROUGH);
    assert(rw_ld_effective_mg_action("SecurityDomain", false, true, &val) == RW_LD_MG_PASSTHROUGH);

    /* Global disable restores 100% passthrough including MobileDeviceMinimumVersion */
    assert(rw_ld_effective_mg_action("MobileDeviceMinimumVersion", true, false, &val) == RW_LD_MG_PASSTHROUGH);
    assert(rw_ld_effective_mg_action("ChipID", true, false, &val) == RW_LD_MG_PASSTHROUGH);
    assert(rw_ld_effective_mg_action("BoardId", true, false, &val) == RW_LD_MG_PASSTHROUGH);
    assert(rw_ld_effective_mg_action("SecurityDomain", true, false, &val) == RW_LD_MG_PASSTHROUGH);

    /* Role-scoped DeviceSupportsLockdown -> kCFBooleanFalse for mobile_storage_proxy only */
    assert(rw_ld_effective_mg_action_for_role(RW_LD_ROLE_STORAGE_PROXY, "DeviceSupportsLockdown", false, false, false, &val) == RW_LD_MG_RETURN_FALSE);
    assert(rw_ld_effective_mg_action_for_role(RW_LD_ROLE_STORAGE_PROXY, "DeviceSupportsLockdown", false, true, false, &val) == RW_LD_MG_RETURN_FALSE);
    assert(rw_ld_effective_mg_action_for_role(RW_LD_ROLE_STORAGE_PROXY, "DeviceSupportsLockdown", true, false, false, &val) == RW_LD_MG_PASSTHROUGH);
    assert(rw_ld_effective_mg_action_for_role(RW_LD_ROLE_LOCKDOWND, "DeviceSupportsLockdown", false, false, false, &val) == RW_LD_MG_PASSTHROUGH);
    assert(rw_ld_effective_mg_action_for_role(RW_LD_ROLE_REMOTED, "DeviceSupportsLockdown", false, false, false, &val) == RW_LD_MG_PASSTHROUGH);
    assert(rw_ld_effective_mg_action_for_role(RW_LD_ROLE_REMOTEPAIRING, "DeviceSupportsLockdown", false, false, false, &val) == RW_LD_MG_PASSTHROUGH);
    assert(rw_ld_effective_mg_action_for_role(RW_LD_ROLE_AMFID, "DeviceSupportsLockdown", false, false, false, &val) == RW_LD_MG_PASSTHROUGH);
    assert(rw_ld_effective_mg_action_for_role(RW_LD_ROLE_NONE, "DeviceSupportsLockdown", false, false, false, &val) == RW_LD_MG_PASSTHROUGH);
}

#define NUM_LATCH_THREADS 8
#define NUM_LATCH_ROUNDS 2000

struct stress_ctx {
    rw_barrier_t start_barrier;
    rw_barrier_t end_barrier;
    struct rw_ld_once_latch latch;
    unsigned int total_wins;
    int stop;
};

static void *latch_worker(void *arg) {
    struct stress_ctx *ctx = (struct stress_ctx *)arg;
    for (;;) {
        rw_barrier_wait(&ctx->start_barrier);
        if (ctx->stop) {
            break;
        }
        if (rw_ld_latch_try_fire(&ctx->latch)) {
            __atomic_fetch_add(&ctx->total_wins, 1u, __ATOMIC_RELAXED);
        }
        rw_barrier_wait(&ctx->end_barrier);
    }
    return NULL;
}

static void test_once_latch_stress(void) {
    struct rw_ld_once_latch single;
    rw_ld_latch_init(&single);
    assert(rw_ld_latch_has_fired(&single) == false);
    assert(rw_ld_latch_try_fire(&single) == true);
    assert(rw_ld_latch_has_fired(&single) == true);
    assert(rw_ld_latch_try_fire(&single) == false);
    assert(rw_ld_latch_try_fire(NULL) == false);
    assert(rw_ld_latch_has_fired(NULL) == false);

    struct stress_ctx ctx;
    memset(&ctx, 0, sizeof(ctx));
    assert(rw_barrier_init(&ctx.start_barrier, NULL, NUM_LATCH_THREADS + 1) == 0);
    assert(rw_barrier_init(&ctx.end_barrier, NULL, NUM_LATCH_THREADS + 1) == 0);

    pthread_t tids[NUM_LATCH_THREADS];
    for (int i = 0; i < NUM_LATCH_THREADS; i++) {
        assert(pthread_create(&tids[i], NULL, latch_worker, &ctx) == 0);
    }

    for (int r = 0; r < NUM_LATCH_ROUNDS; r++) {
        rw_ld_latch_init(&ctx.latch);
        __atomic_store_n(&ctx.total_wins, 0u, __ATOMIC_RELEASE);
        rw_barrier_wait(&ctx.start_barrier);
        rw_barrier_wait(&ctx.end_barrier);
        assert(__atomic_load_n(&ctx.total_wins, __ATOMIC_ACQUIRE) == 1u);
        assert(rw_ld_latch_has_fired(&ctx.latch) == true);
    }

    ctx.stop = 1;
    rw_barrier_wait(&ctx.start_barrier);
    for (int i = 0; i < NUM_LATCH_THREADS; i++) {
        pthread_join(tids[i], NULL);
    }
    rw_barrier_destroy(&ctx.start_barrier);
    rw_barrier_destroy(&ctx.end_barrier);
}

int main(int argc, char **argv) {
    assert(argc == 2);
    test_process_filter();
    test_flag_files(argv[1]);
    test_mg_classification();
    test_once_latch_stress();
    printf("lockdown_fix_core host tests PASSED (%d stress rounds x %d threads)\n",
           NUM_LATCH_ROUNDS, NUM_LATCH_THREADS);
    return 0;
}
"""


def compiler_supports_asan_ubsan(cc: str, workdir: Path) -> bool:
    probe = workdir / "san_probe.c"
    probe_out = workdir / "san_probe"
    probe.write_text("int main(void) { return 0; }\n", encoding="utf-8")
    res = subprocess.run(
        [cc, "-fsanitize=address,undefined", "-fno-sanitize-recover=undefined", str(probe), "-o", str(probe_out)],
        capture_output=True,
        text=True,
        check=False,
    )
    return res.returncode == 0


def find_compilers() -> list[str]:
    out = []
    for cands in (("/usr/bin/clang", "clang"), ("/usr/bin/gcc", "gcc")):
        for cand in cands:
            found = shutil.which(cand)
            if found:
                out.append(found)
                break
    return out


def main() -> int:
    compilers = find_compilers()
    if not compilers:
        print("ERROR: neither clang nor gcc found on PATH", file=sys.stderr)
        return 1

    with tempfile.TemporaryDirectory(prefix="lockdown_fix_host_") as tmpdir:
        tmp = Path(tmpdir)
        src_path = tmp / "test_lockdown_fix.c"
        src_path.write_text(C_TEST_SOURCE, encoding="utf-8")

        env = dict(os.environ)
        env["ASAN_OPTIONS"] = (
            "detect_leaks=0:halt_on_error=1:abort_on_error=1"
            if sys.platform == "darwin"
            else "detect_leaks=1:halt_on_error=1:abort_on_error=1"
        )
        env["UBSAN_OPTIONS"] = "print_stacktrace=1:halt_on_error=1"

        sanitized_runs = 0
        for idx, cc in enumerate(compilers):
            tag = f"{Path(cc).name}_{idx}"
            exe = tmp / f"test_lockdown_fix_{tag}"
            use_san = compiler_supports_asan_ubsan(cc, tmp)
            san_flags = (
                ["-O1", "-fsanitize=address,undefined", "-fno-sanitize-recover=undefined", "-fno-omit-frame-pointer"]
                if use_san else ["-O2"]
            )
            cmd = [
                cc,
                "-std=c11",
                *san_flags,
                "-g",
                "-Wall",
                "-Wextra",
                "-Werror",
                "-pthread",
                f"-I{HERE}",
                str(src_path),
                "-o",
                str(exe),
            ]
            print(f"[+] Compiling with {cc} ({'ASan+UBSan' if use_san else 'strict -O2'}): {' '.join(cmd)}")
            subprocess.run(cmd, check=True)
            case_dir = tmp / f"cases_{tag}"
            case_dir.mkdir()
            print(f"[+] Running {exe.name}...")
            subprocess.run([str(exe), str(case_dir)], env=env, check=True)
            if use_san:
                sanitized_runs += 1

        assert sanitized_runs >= 1, "At least one compiler must execute with ASan+UBSan"

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
