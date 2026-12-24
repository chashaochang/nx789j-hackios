#!/usr/bin/env bash
# Env-parameterized Linux arm64e build script for RedwoodPosterGallery.dylib (0 PrivateFrameworks).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC="${SRC:-$SCRIPT_DIR}"
SDK="${SDK:?Set SDK to your Apple iPhoneOS SDK path}"
LLVM_BIN="${NX789J_LLVM_BIN:-/opt/unixnu-linux/llvm/bin}"
CLT_BIN="${NX789J_CLT_BIN:-/opt/unixnu-linux/CommandLineTools/usr/bin}"
LDID="${LDID:-$(command -v ldid || true)}"
OUT="${OUT:-$SCRIPT_DIR/out/RedwoodPosterGallery.dylib}"
WORK_BASE="${WORK:-${TMPDIR:-/tmp}}"
mkdir -p "$WORK_BASE"
BUILD_TMP="$(mktemp -d "$WORK_BASE/rw-poster-gallery.XXXXXXXX")"
trap 'rm -rf -- "$BUILD_TMP"' EXIT

if [ -z "$LDID" ] || [ ! -x "$LDID" ]; then
    echo "ERROR: Missing executable ldid (set LDID=/path/to/ldid)." >&2
    exit 1
fi

CLANG="$LLVM_BIN/clang"
mkdir -p "$BUILD_TMP/stubs/usr/lib/system" "$(dirname "$OUT")"

# 1. Compile RedwoodPosterGallery.c to arm64e USR00 object
"$CLANG" -target arm64e-apple-ios17.0 -isysroot "$SDK" \
    -Os -fblocks -Wall -Wextra -Wformat=2 -Werror \
    "-D__API_AVAILABLE_PLATFORM_bridgeos(x)=ios,introduced=1.0" \
    -c "$SRC/RedwoodPosterGallery.c" -o "$BUILD_TMP/RedwoodPosterGallery.o"

# 2. Build minimal arm64e stubs for libSystem.B, libobjc.A, CoreFoundation
cat > "$BUILD_TMP/stubs/sys.c" <<'EOF'
void dyld_stub_binder(void){}
void *_NSConcreteStackBlock = 0;
void __error(void){}
void __stack_chk_fail(void){}
void *__stack_chk_guard = 0;
void *__stderrp = 0;
void _dyld_register_func_for_add_image(void){}
void access(void){}
void clock_gettime(void){}
void close(void){}
void closedir(void){}
void dirfd(void){}
void dispatch_after(void){}
void dispatch_get_global_queue(void){}
void dispatch_once_f(void){}
void dispatch_time(void){}
void dlsym(void){}
void faccessat(void){}
void fdopendir(void){}
void fprintf(void){}
void fstatat(void){}
void getenv(void){}
void getprogname(void){}
void mach_port_deallocate(void){}
void *mach_task_self_ = 0;
void memchr(void){}
void memcmp(void){}
void open(void){}
void openat(void){}
void os_unfair_lock_lock(void){}
void os_unfair_lock_unlock(void){}
void readdir(void){}
void strcmp(void){}
void strlen(void){}
void strrchr(void){}
void strstr(void){}
void task_get_special_port(void){}
void unlinkat(void){}
void vsnprintf(void){}
void write(void){}
EOF
"$CLANG" -target arm64e-apple-ios17.0 -fno-builtin -c "$BUILD_TMP/stubs/sys.c" -o "$BUILD_TMP/stubs/sys.o"
"$CLT_BIN/ld" -dylib -arch arm64e -platform_version ios 17.0 17.0 -umbrella System \
    -install_name /usr/lib/system/libsystem_kernel.dylib \
    "$BUILD_TMP/stubs/sys.o" -o "$BUILD_TMP/stubs/usr/lib/system/libsystem_kernel.dylib"
"$CLANG" -target arm64e-apple-ios17.0 -c -x c - <<< 'void _libsystem_anchor(void){}' -o "$BUILD_TMP/stubs/anchor.o"
"$CLT_BIN/ld" -dylib -arch arm64e -platform_version ios 17.0 17.0 -syslibroot "$BUILD_TMP/stubs" \
    -install_name /usr/lib/libSystem.B.dylib \
    -reexport_library "$BUILD_TMP/stubs/usr/lib/system/libsystem_kernel.dylib" \
    "$BUILD_TMP/stubs/anchor.o" -o "$BUILD_TMP/stubs/usr/lib/libSystem.B.dylib"

cat > "$BUILD_TMP/stubs/objc.c" <<'EOF'
void class_getClassMethod(void){}
void class_getInstanceMethod(void){}
void method_getImplementation(void){}
void method_setImplementation(void){}
void objc_autoreleasePoolPop(void){}
void objc_autoreleasePoolPush(void){}
void objc_getClass(void){}
void objc_msgSend(void){}
void sel_registerName(void){}
EOF
"$CLANG" -target arm64e-apple-ios17.0 -fno-builtin -c "$BUILD_TMP/stubs/objc.c" -o "$BUILD_TMP/stubs/objc.o"
"$CLT_BIN/ld" -dylib -arch arm64e -platform_version ios 17.0 17.0 -syslibroot "$BUILD_TMP/stubs" \
    -install_name /usr/lib/libobjc.A.dylib \
    "$BUILD_TMP/stubs/objc.o" "$BUILD_TMP/stubs/usr/lib/libSystem.B.dylib" -o "$BUILD_TMP/stubs/libobjc.A.dylib"

cat > "$BUILD_TMP/stubs/cf.c" <<'EOF'
void CFGetTypeID(void){}
void CFRelease(void){}
void CFStringCreateWithCString(void){}
void CFStringGetCString(void){}
void CFStringGetTypeID(void){}
void *__CFConstantStringClassReference = 0;
void *kCFAllocatorDefault = 0;
EOF
"$CLANG" -target arm64e-apple-ios17.0 -fno-builtin -c "$BUILD_TMP/stubs/cf.c" -o "$BUILD_TMP/stubs/cf.o"
"$CLT_BIN/ld" -dylib -arch arm64e -platform_version ios 17.0 17.0 -syslibroot "$BUILD_TMP/stubs" \
    -install_name /System/Library/Frameworks/CoreFoundation.framework/CoreFoundation \
    "$BUILD_TMP/stubs/cf.o" "$BUILD_TMP/stubs/usr/lib/libSystem.B.dylib" -o "$BUILD_TMP/stubs/CoreFoundation"

# 3. Link & ldid-sign arm64e USR00 RedwoodPosterGallery.dylib
"$CLT_BIN/ld" -dylib -arch arm64e -platform_version ios 17.0 17.0 -syslibroot "$BUILD_TMP/stubs" \
    -install_name /var/jb/usr/lib/TweakInject/RedwoodPosterGallery.dylib \
    "$BUILD_TMP/RedwoodPosterGallery.o" \
    "$BUILD_TMP/stubs/usr/lib/libSystem.B.dylib" \
    "$BUILD_TMP/stubs/libobjc.A.dylib" \
    "$BUILD_TMP/stubs/CoreFoundation" \
    -o "$BUILD_TMP/RedwoodPosterGallery.dylib"

"$CLT_BIN/strip" -x "$BUILD_TMP/RedwoodPosterGallery.dylib"
cp -f "$BUILD_TMP/RedwoodPosterGallery.dylib" "$OUT"
"$LDID" -Cadhoc -Hsha256 -S "$OUT"

"$CLT_BIN/otool" -hv "$OUT" | grep -q "USR00"
deps=$("$CLT_BIN/otool" -L "$OUT")
if [[ -z "$deps" || "$deps" == *PrivateFrameworks* ]]; then
    echo "ERROR: Missing dependency list or forbidden PrivateFrameworks dependency in $OUT" >&2
    exit 1
fi
echo "REDWOOD_POSTER_GALLERY_BUILT_OK: $OUT"
