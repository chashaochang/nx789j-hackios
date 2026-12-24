#!/usr/bin/env bash
# Env-parameterized Linux arm64e MH_BUNDLE builder for userland/audio_plugin.c (RedwoodAudio.driver).
# Required env vars: AUDIO_SRC (dir with audio_plugin.c), ADDED_SYS (patches/xnu-12377/added/bsd/sys), SDK.
set -euo pipefail

AUDIO_SRC="${AUDIO_SRC:?Set AUDIO_SRC to directory containing audio_plugin.c}"
ADDED_SYS="${ADDED_SYS:?Set ADDED_SYS to patches/xnu-12377/added/bsd/sys}"
SDK="${SDK:?Set SDK to your Apple iPhoneOS SDK path}"
LLVM_BIN="${NX789J_LLVM_BIN:-/opt/unixnu-linux/llvm/bin}"
CLT_BIN="${NX789J_CLT_BIN:-/opt/unixnu-linux/CommandLineTools/usr/bin}"
LDID="${LDID:-$(command -v ldid || true)}"
OUT="${OUT:-$PWD/out/RedwoodAudio.ldid}"
WORK_BASE="${WORK:-${TMPDIR:-/tmp}}"
mkdir -p "$WORK_BASE"
BUILD_TMP="$(mktemp -d "$WORK_BASE/rw-audio-build.XXXXXXXX")"
trap 'rm -rf -- "$BUILD_TMP"' EXIT

if [ -z "$LDID" ] || [ ! -x "$LDID" ]; then
    echo "ERROR: Missing executable ldid (set LDID=/path/to/ldid)." >&2
    exit 1
fi

CLANG="$LLVM_BIN/clang"
mkdir -p "$BUILD_TMP/stubs/usr/lib/system" "$(dirname "$OUT")"

# 1. Compile audio_plugin.c to arm64e USR00 object (strict -Wall -Wextra -Werror)
"$CLANG" -target arm64e-apple-ios26.0 -isysroot "$SDK" \
    -O1 -Wall -Wextra -Werror -Wno-four-char-constants \
    '-D__API_AVAILABLE_PLATFORM_bridgeos(x)=ios,introduced=1.0' \
    -I"$ADDED_SYS" \
    -c "$AUDIO_SRC/audio_plugin.c" -o "$BUILD_TMP/audio_plugin.o"

# 2. Minimal arm64e stubs for libSystem.B.dylib & CoreFoundation (0 PrivateFrameworks)
cat > "$BUILD_TMP/stubs/sys.c" <<'EOF'
void *__stack_chk_guard = 0;
void dyld_stub_binder(void) {}
void __stack_chk_fail(void) {}
void __error(void) {}
void __memset_chk(void) {}
void access(void) {}
void bzero(void) {}
void close(void) {}
void dlsym(void) {}
void getenv(void) {}
void ioctl(void) {}
void mach_absolute_time(void) {}
void mach_timebase_info(void) {}
void memcpy(void) {}
void open(void) {}
void pthread_cond_broadcast(void) {}
void pthread_cond_wait(void) {}
void pthread_mutex_lock(void) {}
void pthread_mutex_unlock(void) {}
void read(void) {}
void strerror(void) {}
void strstr(void) {}
void sysctlbyname(void) {}
void vsnprintf(void) {}
void write(void) {}
EOF
"$CLANG" -target arm64e-apple-ios26.0 -fno-builtin -c "$BUILD_TMP/stubs/sys.c" -o "$BUILD_TMP/stubs/sys.o"
"$CLT_BIN/ld" -dylib -arch arm64e -platform_version ios 26.0 16.4 -umbrella System \
    -install_name /usr/lib/system/libsystem_kernel.dylib \
    "$BUILD_TMP/stubs/sys.o" -o "$BUILD_TMP/stubs/usr/lib/system/libsystem_kernel.dylib"

"$CLANG" -target arm64e-apple-ios26.0 -c -x c - -o "$BUILD_TMP/stubs/anchor.o" <<< 'void _libsystem_anchor(void){}'
"$CLT_BIN/ld" -dylib -arch arm64e -platform_version ios 26.0 16.4 -syslibroot "$BUILD_TMP/stubs" \
    -compatibility_version 1.0 -current_version 1319.100.3 \
    -install_name /usr/lib/libSystem.B.dylib \
    -reexport_library "$BUILD_TMP/stubs/usr/lib/system/libsystem_kernel.dylib" \
    "$BUILD_TMP/stubs/anchor.o" -o "$BUILD_TMP/stubs/usr/lib/libSystem.B.dylib"

cat > "$BUILD_TMP/stubs/cf.c" <<'EOF'
void *__CFConstantStringClassReference = 0;
void *kCFAllocatorSystemDefault = 0;
void CFEqual(void) {}
void CFRelease(void) {}
void CFRetain(void) {}
void CFStringGetCStringPtr(void) {}
void CFUUIDCreateFromUUIDBytes(void) {}
void CFUUIDGetConstantUUIDWithBytes(void) {}
EOF
"$CLANG" -target arm64e-apple-ios26.0 -c "$BUILD_TMP/stubs/cf.c" -o "$BUILD_TMP/stubs/cf.o"
"$CLT_BIN/ld" -dylib -arch arm64e -platform_version ios 26.0 16.4 -syslibroot "$BUILD_TMP/stubs" \
    -compatibility_version 150.0 -current_version 1971.0 \
    -install_name /System/Library/Frameworks/CoreFoundation.framework/CoreFoundation \
    "$BUILD_TMP/stubs/cf.o" "$BUILD_TMP/stubs/usr/lib/libSystem.B.dylib" -o "$BUILD_TMP/stubs/CoreFoundation"

# 3. Link arm64e USR00 MH_BUNDLE, strip & ldid-sign
"$CLT_BIN/ld" -bundle -arch arm64e -platform_version ios 26.0 16.4 -syslibroot "$BUILD_TMP/stubs" \
    "$BUILD_TMP/audio_plugin.o" \
    "$BUILD_TMP/stubs/CoreFoundation" \
    "$BUILD_TMP/stubs/usr/lib/libSystem.B.dylib" \
    -o "$BUILD_TMP/RedwoodAudio.unsigned"

"$CLT_BIN/strip" -x "$BUILD_TMP/RedwoodAudio.unsigned"
cp -f "$BUILD_TMP/RedwoodAudio.unsigned" "$OUT"
"$LDID" -Cadhoc -Hsha256 -S "$OUT"

"$CLT_BIN/otool" -hv "$OUT" | grep -q "USR00.*BUNDLE"
deps=$("$CLT_BIN/otool" -L "$OUT")
if [[ -z "$deps" || "$deps" == *PrivateFrameworks* ]]; then
    echo "ERROR: Missing dependency list or forbidden PrivateFrameworks dependency in $OUT" >&2
    exit 1
fi
"$CLT_BIN/nm" -gU "$OUT" | grep -q " _RedwoodAudio_Create\$"
echo "REDWOOD_AUDIO_BUILT_AND_SIGNED_OK: $OUT"
