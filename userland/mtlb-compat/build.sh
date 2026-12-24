#!/usr/bin/env bash
# Cross-compile RedwoodMtlbCompat.dylib (arm64e, 0 PrivateFrameworks) on Linux
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORK_BASE="${WORK:-${TMPDIR:-/tmp}}"
mkdir -p "$WORK_BASE"
BUILD_TMP="$(mktemp -d "$WORK_BASE/rw-mtlb-compat.XXXXXXXX")"
trap 'rm -rf -- "$BUILD_TMP"' EXIT
SDK="${SDK:?Set SDK to your Apple iPhoneOS.sdk path}"
CLANG="${CLANG:-/opt/unixnu-linux/llvm/bin/clang}"
CLT="${CLT:-/opt/unixnu-linux/CommandLineTools/usr/bin}"
LDID="${LDID:-ldid}"
OUT="${OUT:-$SCRIPT_DIR/out/RedwoodMtlbCompat.dylib}"

mkdir -p "$BUILD_TMP/stubs/usr/lib/system" "$(dirname "$OUT")"

CFLAGS=(
    -target arm64e-apple-ios17.0 -isysroot "$SDK"
    -O2 -Wall -Wextra -Werror
    "-D__API_AVAILABLE_PLATFORM_bridgeos(x)=ios,introduced=1.0"
    -I"$SCRIPT_DIR"
)
"$CLANG" "${CFLAGS[@]}" -c "$SCRIPT_DIR/mtlb_llvm35_upgrade.c" -o "$BUILD_TMP/upgrade.o"
"$CLANG" "${CFLAGS[@]}" -c "$SCRIPT_DIR/RedwoodMtlbCompat.c"   -o "$BUILD_TMP/compat.o"

# Minimal arm64e stubs for libSystem.B.dylib and libobjc.A.dylib (zero PrivateFrameworks)
cat > "$BUILD_TMP/stubs/sys.c" <<'EOF'
void dyld_stub_binder(void){}
void __stack_chk_fail(void){}
void __stack_chk_guard(void){}
void __snprintf_chk(void){}
void __memcpy_chk(void){}
void _dyld_register_func_for_add_image(void){}
void _dispatch_data_destructor_free(void){}
void bzero(void){}
void calloc(void){}
void close(void){}
void dispatch_data_create(void){}
void dispatch_data_create_map(void){}
void dispatch_release(void){}
void free(void){}
void getpid(void){}
void getprogname(void){}
void malloc(void){}
void memcmp(void){}
void memcpy(void){}
void memset(void){}
void open(void){}
void pthread_mutex_lock(void){}
void pthread_mutex_unlock(void){}
void qsort(void){}
void read(void){}
void realloc(void){}
void snprintf(void){}
void stat(void){}
void strlen(void){}
void write(void){}
EOF
"$CLANG" -target arm64e-apple-ios17.0 -fno-builtin -c "$BUILD_TMP/stubs/sys.c" -o "$BUILD_TMP/stubs/sys.o"
"$CLT/ld" -dylib -arch arm64e -platform_version ios 17.0 17.0 -umbrella System \
    -install_name /usr/lib/system/libsystem_kernel.dylib \
    "$BUILD_TMP/stubs/sys.o" -o "$BUILD_TMP/stubs/usr/lib/system/libsystem_kernel.dylib"
"$CLANG" -target arm64e-apple-ios17.0 -c -x c - <<< 'void _libsystem_anchor(void){}' -o "$BUILD_TMP/stubs/anchor.o"
"$CLT/ld" -dylib -arch arm64e -platform_version ios 17.0 17.0 -syslibroot "$BUILD_TMP/stubs" \
    -install_name /usr/lib/libSystem.B.dylib \
    -reexport_library "$BUILD_TMP/stubs/usr/lib/system/libsystem_kernel.dylib" \
    "$BUILD_TMP/stubs/anchor.o" -o "$BUILD_TMP/stubs/usr/lib/libSystem.B.dylib"

cat > "$BUILD_TMP/stubs/objc.c" <<'EOF'
void class_getInstanceMethod(void){}
void method_getImplementation(void){}
void method_setImplementation(void){}
void objc_getClass(void){}
void objc_msgSend(void){}
void object_getClass(void){}
void sel_registerName(void){}
EOF
"$CLANG" -target arm64e-apple-ios17.0 -c "$BUILD_TMP/stubs/objc.c" -o "$BUILD_TMP/stubs/objc.o"
"$CLT/ld" -dylib -arch arm64e -platform_version ios 17.0 17.0 -syslibroot "$BUILD_TMP/stubs" \
    -install_name /usr/lib/libobjc.A.dylib \
    "$BUILD_TMP/stubs/objc.o" "$BUILD_TMP/stubs/usr/lib/libSystem.B.dylib" -o "$BUILD_TMP/stubs/libobjc.A.dylib"

"$CLT/ld" -dylib -arch arm64e -platform_version ios 17.0 17.0 -syslibroot "$BUILD_TMP/stubs" \
    -install_name /redwood/lib/RedwoodMtlbCompat.dylib \
    "$BUILD_TMP/upgrade.o" "$BUILD_TMP/compat.o" \
    "$BUILD_TMP/stubs/usr/lib/libSystem.B.dylib" \
    "$BUILD_TMP/stubs/libobjc.A.dylib" \
    -o "$BUILD_TMP/RedwoodMtlbCompat.dylib"

"$CLT/strip" -x "$BUILD_TMP/RedwoodMtlbCompat.dylib"
"$LDID" -Cadhoc -Hsha256 -S -Icom.redwood.mtlbcompat "$BUILD_TMP/RedwoodMtlbCompat.dylib"
cp "$BUILD_TMP/RedwoodMtlbCompat.dylib" "$OUT"

"$CLT/otool" -L "$OUT"
echo "Built $OUT"
