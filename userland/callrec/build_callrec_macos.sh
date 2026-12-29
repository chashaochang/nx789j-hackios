#!/usr/bin/env bash
set -euo pipefail

WORK_DIR="$HOME/nx789j-private/work/callrec"
OUT_DIR="$WORK_DIR/out"
ADDED_SYS="/var/tmp/xnu-256g/xnu-12377/bsd/sys"
SDK="$(xcrun --sdk iphoneos --show-sdk-path)"
CLANG="$(xcrun --sdk iphoneos --find clang)"
LD="$(xcrun --sdk iphoneos --find ld)"
STRIP="$(xcrun --sdk iphoneos --find strip)"
OTOOL="$(xcrun --sdk iphoneos --find otool)"
NM="$(xcrun --sdk iphoneos --find nm)"
LDID="/opt/homebrew/bin/ldid"

if [ ! -x "$LDID" ]; then
    echo "ERROR: Missing $LDID" >&2
    exit 1
fi

BUILD_TMP="$(mktemp -d "${TMPDIR:-/tmp}/rw-callrec-build.XXXXXXXX")"
trap 'rm -rf -- "$BUILD_TMP"' EXIT
mkdir -p "$OUT_DIR" "$BUILD_TMP/stubs/usr/lib/system"

# 1. Build RedwoodAudio (arm64e USR00 MH_BUNDLE)
echo "=== [1/3] Building RedwoodAudio (arm64e MH_BUNDLE) ==="
"$CLANG" -target arm64e-apple-ios26.0 -isysroot "$SDK" \
    -O1 -Wall -Wextra -Werror -Wno-four-char-constants \
    '-D__API_AVAILABLE_PLATFORM_bridgeos(x)=ios,introduced=1.0' \
    -I"$WORK_DIR" \
    -c "$WORK_DIR/audio_plugin.c" -o "$BUILD_TMP/audio_plugin.o"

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
void fstat(void) {}
void getenv(void) {}
void ioctl(void) {}
void mach_absolute_time(void) {}
void mach_timebase_info(void) {}
void memcpy(void) {}
void mmap(void) {}
void munmap(void) {}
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
"$LD" -dylib -arch arm64e -platform_version ios 26.0 16.4 -umbrella System \
    -install_name /usr/lib/system/libsystem_kernel.dylib \
    "$BUILD_TMP/stubs/sys.o" -o "$BUILD_TMP/stubs/usr/lib/system/libsystem_kernel.dylib"

"$CLANG" -target arm64e-apple-ios26.0 -c -x c - -o "$BUILD_TMP/stubs/anchor.o" <<< 'void _libsystem_anchor(void){}'
"$LD" -dylib -arch arm64e -platform_version ios 26.0 16.4 -syslibroot "$BUILD_TMP/stubs" \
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
"$LD" -dylib -arch arm64e -platform_version ios 26.0 16.4 -syslibroot "$BUILD_TMP/stubs" \
    -compatibility_version 150.0 -current_version 1971.0 \
    -install_name /System/Library/Frameworks/CoreFoundation.framework/CoreFoundation \
    "$BUILD_TMP/stubs/cf.o" "$BUILD_TMP/stubs/usr/lib/libSystem.B.dylib" -o "$BUILD_TMP/stubs/CoreFoundation"

"$LD" -bundle -arch arm64e -platform_version ios 26.0 16.4 -syslibroot "$BUILD_TMP/stubs" \
    "$BUILD_TMP/audio_plugin.o" \
    "$BUILD_TMP/stubs/CoreFoundation" \
    "$BUILD_TMP/stubs/usr/lib/libSystem.B.dylib" \
    -o "$BUILD_TMP/RedwoodAudio.unsigned"

"$STRIP" -x "$BUILD_TMP/RedwoodAudio.unsigned"
cp -f "$BUILD_TMP/RedwoodAudio.unsigned" "$OUT_DIR/RedwoodAudio"
"$LDID" -Cadhoc -Hsha256 -S "$OUT_DIR/RedwoodAudio"

"$OTOOL" -hv "$OUT_DIR/RedwoodAudio" | grep -q "USR00.*BUNDLE"
"$NM" -gU "$OUT_DIR/RedwoodAudio" | grep -q " _RedwoodAudio_Create\$"
deps_ra="$("$OTOOL" -L "$OUT_DIR/RedwoodAudio")"
if [[ "$deps_ra" == *PrivateFrameworks* ]]; then
    echo "ERROR: PrivateFrameworks found in RedwoodAudio" >&2
    exit 1
fi

# 2. Build rw-callrecd (arm64e, -fobjc-arc, public frameworks only)
echo "=== [2/3] Building rw-callrecd (arm64e ObjC ARC) ==="
"$CLANG" -target arm64e-apple-ios26.0 -isysroot "$SDK" \
    -O2 -Wall -Wextra -Werror -fobjc-arc \
    -I"$WORK_DIR" \
    "$WORK_DIR/rw_callrecd.m" \
    -framework Foundation -framework AudioToolbox -framework CallKit -framework CoreFoundation \
    -o "$BUILD_TMP/rw-callrecd.unsigned"

"$STRIP" -x "$BUILD_TMP/rw-callrecd.unsigned"
cp -f "$BUILD_TMP/rw-callrecd.unsigned" "$OUT_DIR/rw-callrecd"
"$LDID" -Cadhoc -Hsha256 -S "$OUT_DIR/rw-callrecd"

deps_d="$("$OTOOL" -L "$OUT_DIR/rw-callrecd")"
if [[ "$deps_d" == *PrivateFrameworks* ]]; then
    echo "ERROR: PrivateFrameworks found in rw-callrecd" >&2
    exit 1
fi

# 3. Build rw-callrecctl (arm64e C11 CLI)
echo "=== [3/3] Building rw-callrecctl (arm64e C11) ==="
"$CLANG" -target arm64e-apple-ios26.0 -isysroot "$SDK" \
    -std=c11 -O2 -Wall -Wextra -Werror \
    -I"$WORK_DIR" \
    "$WORK_DIR/rw_callrecctl.c" \
    -o "$BUILD_TMP/rw-callrecctl.unsigned"

"$STRIP" -x "$BUILD_TMP/rw-callrecctl.unsigned"
cp -f "$BUILD_TMP/rw-callrecctl.unsigned" "$OUT_DIR/rw-callrecctl"
"$LDID" -Cadhoc -Hsha256 -S "$OUT_DIR/rw-callrecctl"

deps_ctl="$("$OTOOL" -L "$OUT_DIR/rw-callrecctl")"
if [[ "$deps_ctl" == *PrivateFrameworks* ]]; then
    echo "ERROR: PrivateFrameworks found in rw-callrecctl" >&2
    exit 1
fi

cp -f "$WORK_DIR/com.redwood.callrecd.plist" "$OUT_DIR/com.redwood.callrecd.plist"
cp -f "$WORK_DIR/callrec.conf" "$OUT_DIR/callrec.conf"

echo ""
echo "=== Verification Summary ==="
file "$OUT_DIR/RedwoodAudio" "$OUT_DIR/rw-callrecd" "$OUT_DIR/rw-callrecctl"
echo "--- RedwoodAudio header ---"
"$OTOOL" -hv "$OUT_DIR/RedwoodAudio"
echo "--- RedwoodAudio exports ---"
"$NM" -gU "$OUT_DIR/RedwoodAudio"
echo "--- otool -L RedwoodAudio ---"
"$OTOOL" -L "$OUT_DIR/RedwoodAudio"
echo "--- otool -L rw-callrecd ---"
"$OTOOL" -L "$OUT_DIR/rw-callrecd"
echo "--- otool -L rw-callrecctl ---"
"$OTOOL" -L "$OUT_DIR/rw-callrecctl"
echo "--- SHA-256 ---"
shasum -a 256 "$OUT_DIR/RedwoodAudio" "$OUT_DIR/rw-callrecd" "$OUT_DIR/rw-callrecctl" "$OUT_DIR/com.redwood.callrecd.plist" "$OUT_DIR/callrec.conf"
echo "BUILD_ALL_OK"
