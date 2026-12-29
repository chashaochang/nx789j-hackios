#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
# macOS Xcode native adaptation of upstream scripts/userland/build_nacd_deps.sh
# Builds pure-arm64 (non-PAC, strict W^X mprotect) static libraries required by
# userland/redwood_nacd.mm:
#   - libunicorn_arm64.a  (Unicorn Engine 2.1.1, GPL-2.0-or-later, ARM64 target)
#   - libipa_nac_ios.a    (WindySha/iOSStore NAC/AEA/APFS/dyld-cache subset, MIT)

set -euo pipefail

UNICORN_SHA="d568885d64c89db5b9a722f0c1bef05aa92f84ca"   # v2.1.1
IOSSTORE_SHA="9883225cbacb7af257477d009eaa2ef1dda2abba"

WORK_DIR="${WORK_DIR:-$PWD}"
OUT_DIR="${OUT_DIR:-$WORK_DIR/deps}"
STAGE_DIR="${STAGE_DIR:-$WORK_DIR/stage}"
SDK="${IOS_SDK:-$(xcrun --sdk iphoneos --show-sdk-path)}"
JOBS="${JOBS:-$(sysctl -n hw.ncpu)}"

CC="$(xcrun --sdk iphoneos --find clang)"
CXX="$(xcrun --sdk iphoneos --find clang++)"
AR="$(xcrun --sdk iphoneos --find ar)"
RANLIB="$(xcrun --sdk iphoneos --find ranlib)"
LIPO="$(xcrun --sdk iphoneos --find lipo)"

echo "SDK: $SDK"
echo "CC:  $CC"
echo "CXX: $CXX"
echo "JOBS: $JOBS"

mkdir -p "$OUT_DIR/lib" "$OUT_DIR/include" "$OUT_DIR/obj/ipa_nac" "$STAGE_DIR"

clone_pinned() {
  local name="$1" url="$2" sha="$3"
  local dir="$STAGE_DIR/$name"
  if [ ! -d "$dir/.git" ]; then
    git clone --filter=blob:none "$url" "$dir"
  fi
  git -C "$dir" checkout --force "$sha"
}

echo "==> [1/3] Checking pinned upstream sources..."
clone_pinned "unicorn-2.1.1" "https://github.com/unicorn-engine/unicorn.git" "$UNICORN_SHA"
clone_pinned "iOSStore" "https://github.com/WindySha/iOSStore.git" "$IOSSTORE_SHA"

echo "==> [2/3] Patching & building Unicorn 2.1.1 (pure arm64 non-PAC strict W^X)..."
UC_SRC="$STAGE_DIR/unicorn-2.1.1"
UC_BUILD="$STAGE_DIR/unicorn-build-arm64"
python3 - "$UC_SRC" <<'PYWX'
import pathlib, sys
root = pathlib.Path(sys.argv[1])

# 1. Patch qemu/accel/tcg/translate-all.c for strict W^X mprotect transitions
tb_gen = root / "qemu/accel/tcg/translate-all.c"
txt = tb_gen.read_text(encoding="utf-8")
changed = False

if "RW_IOS_STRICT_WX_MPROTECT" not in txt:
    # 1a. Allocate code_gen_buffer RW (never RWX)
    old_prot_a = "int prot = PROT_WRITE | PROT_READ | PROT_EXEC;"
    old_prot_b = "int prot = PROT_READ | PROT_WRITE | PROT_EXEC;"
    new_prot = "int prot = PROT_READ | PROT_WRITE; /* RW_IOS_STRICT_WX_MPROTECT */"
    if old_prot_a in txt:
        txt = txt.replace(old_prot_a, new_prot, 1)
    elif old_prot_b in txt:
        txt = txt.replace(old_prot_b, new_prot, 1)
    elif "PROT_READ | PROT_WRITE /* RW_IOS_STRICT_WX_PATCHED */" in txt:
        txt = txt.replace("PROT_READ | PROT_WRITE /* RW_IOS_STRICT_WX_PATCHED */", "PROT_READ | PROT_WRITE /* RW_IOS_STRICT_WX_MPROTECT */", 1)
    else:
        raise AssertionError("unexpected alloc_code_gen_buffer prot line in translate-all.c")

    # 1b. Unlock code_gen_buffer before translating a TB in tb_gen_code()
    old_gen = "#ifdef HAVE_PTHREAD_JIT_PROTECT\n    tb_exec_unlock(cpu->uc);"
    new_gen = "#if defined(HAVE_PTHREAD_JIT_PROTECT) || defined(RW_IOS_STRICT_WX_MPROTECT)\n    tb_exec_unlock(cpu->uc);"
    assert old_gen in txt, "unexpected tb_gen_code tb_exec_unlock guard"
    txt = txt.replace(old_gen, new_gen, 1)

    # 1c. Implement tb_exec_is_locked / tb_exec_change using mprotect RW <-> RX
    old_else = "#else /* not needed on non-Darwin platforms */"
    new_elif = """#elif defined(RW_IOS_STRICT_WX_MPROTECT)
static bool tb_exec_is_locked(struct uc_struct *uc)
{
    return uc->current_executable;
}

static void tb_exec_change(struct uc_struct *uc, bool executable)
{
    TCGContext *tcg_ctx = uc ? uc->tcg_ctx : NULL;
    if (!tcg_ctx || !tcg_ctx->initial_buffer || !tcg_ctx->initial_buffer_size) {
        return;
    }
    if (uc->current_executable == executable) {
        return;
    }
    size_t page_size = uc->qemu_real_host_page_size ? uc->qemu_real_host_page_size : 16384u;
    size_t wx_size = tcg_ctx->initial_buffer_size;
    if (tcg_ctx->region.end &&
        (uintptr_t)tcg_ctx->region.end > (uintptr_t)tcg_ctx->initial_buffer) {
        wx_size = (size_t)((uintptr_t)tcg_ctx->region.end - (uintptr_t)tcg_ctx->initial_buffer);
    } else if (wx_size > page_size) {
        wx_size -= page_size;
    }
    int prot = executable ? (PROT_READ | PROT_EXEC) : (PROT_READ | PROT_WRITE);
    if (mprotect(tcg_ctx->initial_buffer, wx_size, prot) == 0) {
        uc->current_executable = executable;
    } else {
        static int logged = 0;
        if (!logged) {
            logged = 1;
            fprintf(stderr, "unicorn strict W^X mprotect(exec=%d, sz=%zu) failed errno=%d\\n",
                    executable ? 1 : 0, wx_size, errno);
        }
    }
}
#else /* not needed on non-Darwin platforms */"""
    assert old_else in txt, "unexpected tb_exec_change #else marker"
    txt = txt.replace(old_else, new_elif, 1)
    tb_gen.write_text(txt, encoding="utf-8")
    changed = True
    print("Patched translate-all.c for RW_IOS_STRICT_WX_MPROTECT")
else:
    print("translate-all.c already patched for RW_IOS_STRICT_WX_MPROTECT")

# 2. Patch qemu/accel/tcg/cpu-exec.c so tb_add_jump() always sees writable TB buffer
cpu_exec = root / "qemu/accel/tcg/cpu-exec.c"
ctxt = cpu_exec.read_text(encoding="utf-8")
if "RW_IOS_STRICT_WX_MPROTECT" not in ctxt:
    old_add = "    /* See if we can patch the calling TB. */\n    if (last_tb) {\n        tb_add_jump(last_tb, tb_exit, tb);\n    }"
    new_add = """    /* See if we can patch the calling TB. */
#ifdef RW_IOS_STRICT_WX_MPROTECT
    if (last_tb) {
        tb_exec_unlock(uc);
    }
#endif
    if (last_tb) {
        tb_add_jump(last_tb, tb_exit, tb);
    }"""
    assert old_add in ctxt, "unexpected tb_add_jump call site in cpu-exec.c"
    ctxt = ctxt.replace(old_add, new_add, 1)
    cpu_exec.write_text(ctxt, encoding="utf-8")
    changed = True
    print("Patched cpu-exec.c for RW_IOS_STRICT_WX_MPROTECT")
else:
    print("cpu-exec.c already patched for RW_IOS_STRICT_WX_MPROTECT")
PYWX

if [ ! -s "$OUT_DIR/lib/libunicorn_arm64.a" ] || [ "${FORCE_REBUILD:-0}" = "1" ]; then
  rm -rf "$UC_BUILD"
  cmake -S "$UC_SRC" -B "$UC_BUILD" -G Ninja \
    -DCMAKE_SYSTEM_NAME=Darwin \
    -DCMAKE_OSX_ARCHITECTURES=arm64 \
    -DCMAKE_OSX_SYSROOT="$SDK" \
    -DCMAKE_C_COMPILER="$CC" \
    -DCMAKE_CXX_COMPILER="$CXX" \
    -DCMAKE_AR="$AR" \
    -DCMAKE_RANLIB="$RANLIB" \
    -DCMAKE_C_FLAGS="-target arm64-apple-ios26.0 -O2 -DRW_IOS_STRICT_WX_MPROTECT=1" \
    -DCMAKE_CXX_FLAGS="-target arm64-apple-ios26.0 -O2 -DRW_IOS_STRICT_WX_MPROTECT=1" \
    -DCMAKE_TRY_COMPILE_TARGET_TYPE=STATIC_LIBRARY \
    -DUNICORN_ARCH="aarch64" \
    -DBUILD_SHARED_LIBS=OFF \
    -DUNICORN_BUILD_TESTS=OFF \
    -DUNICORN_INSTALL=OFF
  cmake --build "$UC_BUILD" --target all -j "$JOBS"
  cp -f "$UC_BUILD/libunicorn.a" "$OUT_DIR/lib/libunicorn_arm64.a"
fi
cp -rf "$UC_SRC/include/unicorn" "$OUT_DIR/include/"
"$LIPO" -info "$OUT_DIR/lib/libunicorn_arm64.a"
"$LIPO" -info "$OUT_DIR/lib/libunicorn_arm64.a" | grep -q "architecture: arm64$"

echo "==> [3/3] Building WindySha/iOSStore NAC static subset (arm64)..."
IOSSTORE_CPP="$STAGE_DIR/iOSStore/app/src/main/cpp"
SRCS=(
  assets/apfs.cpp assets/decmpfs.cpp assets/dyld_cache.cpp assets/dyld_export.cpp
  assets/lzbitmap.cpp assets/lzfse.cpp assets/sap_aea.cpp assets/sap_archive.cpp
  assets/sap_remote.cpp assets/sap_system_os.cpp
  core/bytes.cpp core/compress.cpp core/crypto.cpp core/crypto_aes.cpp
  core/crypto_p256.cpp core/crypto_rsa.cpp core/der.cpp core/error.cpp
  core/fmt.cpp core/fs.cpp core/http.cpp core/io.cpp core/json.cpp
  core/log.cpp core/operation.cpp core/strings.cpp core/timeutil.cpp
  core/url.cpp core/zip.cpp
  emu/unicorn_engine.cpp
  sap/arm64_compat.cpp sap/machfixups.cpp sap/machimage.cpp
  sap/sap_images.cpp sap/sap_machine.cpp sap/sap_prelinked.cpp
  sap/sap_shims.cpp sap/sap_util.cpp
)
OBJS=()
for rel in "${SRCS[@]}"; do
  obj="$OUT_DIR/obj/ipa_nac/${rel//\//_}"
  obj="${obj%.cpp}.o"
  OBJS+=("$obj")
done

# Portable parallel compilation for macOS Bash 3.2 (no wait -n)
printf '%s\0' "${SRCS[@]}" | xargs -0 -n 1 -P "$JOBS" env \
  CXX="$CXX" SDK="$SDK" IOSSTORE_CPP="$IOSSTORE_CPP" OUT_DIR="$OUT_DIR" \
  bash -c '
    set -euo pipefail
    rel="$1"
    obj="$OUT_DIR/obj/ipa_nac/${rel//\//_}"
    obj="${obj%.cpp}.o"
    "$CXX" -target arm64-apple-ios26.0 -isysroot "$SDK" \
      -std=c++20 -O2 -I"$IOSSTORE_CPP" -isystem "$OUT_DIR/include" \
      -c "$IOSSTORE_CPP/$rel" -o "$obj"
  ' _

rm -f "$OUT_DIR/lib/libipa_nac_ios.a"
"$AR" rcs "$OUT_DIR/lib/libipa_nac_ios.a" "${OBJS[@]}"
"$RANLIB" "$OUT_DIR/lib/libipa_nac_ios.a"
"$LIPO" -info "$OUT_DIR/lib/libipa_nac_ios.a"
"$LIPO" -info "$OUT_DIR/lib/libipa_nac_ios.a" | grep -q "architecture: arm64$"
ln -sfn "$STAGE_DIR/iOSStore" "$OUT_DIR/iOSStore"

echo "DONE: $OUT_DIR/lib/libunicorn_arm64.a + $OUT_DIR/lib/libipa_nac_ios.a"
