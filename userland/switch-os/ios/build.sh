#!/usr/bin/env bash
# Build SwitchToAndroid.app + nx-reboot-android (arm64e, 0 PrivateFrameworks)
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORK_BASE="${WORK:-${TMPDIR:-/tmp}}"
mkdir -p "$WORK_BASE"
BUILD_TMP="$(mktemp -d "$WORK_BASE/ios-switch-android.XXXXXXXX")"
trap 'rm -rf -- "$BUILD_TMP"' EXIT
SDK="${SDK:?Set SDK to your iPhoneOS.xnu.sdk path (iPhoneOS16.5.sdk lacks sys/reboot.h)}"
CLANG="${CLANG:-/opt/unixnu-linux/llvm/bin/clang}"
CLT="${CLT:-/opt/unixnu-linux/CommandLineTools/usr/bin}"
LDID="${LDID:-ldid}"
OUT_DIR="${OUT_DIR:-$SCRIPT_DIR/out}"

mkdir -p "$BUILD_TMP/stubs/usr/lib/system" "$OUT_DIR/SwitchToAndroid.app"

"$CLANG" -target arm64e-apple-ios17.0 -isysroot "$SDK" -O2 -Wall -Wextra -Werror \
    "-D__API_AVAILABLE_PLATFORM_bridgeos(x)=ios,introduced=1.0" \
    -c "$SCRIPT_DIR/nx_reboot_android.c" -o "$BUILD_TMP/nx_reboot_android.o"

"$CLANG" -target arm64e-apple-ios17.0 -isysroot "$SDK" -O2 -fobjc-arc -fblocks -Wall -Wextra -Werror \
    "-D__API_AVAILABLE_PLATFORM_bridgeos(x)=ios,introduced=1.0" \
    -c "$SCRIPT_DIR/SwitchToAndroid.m" -o "$BUILD_TMP/SwitchToAndroid.o"

cat > "$BUILD_TMP/stubs/sys.c" <<'EOF'
void dyld_stub_binder(void){}
void _NSConcreteStackBlock(void){}
void _NSConcreteGlobalBlock(void){}
void __stack_chk_fail(void){}
void __stack_chk_guard(void){}
void __error(void){}
void environ(void){}
void exit(void){}
void posix_spawn(void){}
void reboot(void){}
void reboot3(void){}
void setgid(void){}
void setuid(void){}
void sync(void){}
void waitpid(void){}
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
void objc_alloc(void){}
void objc_alloc_init(void){}
void objc_autoreleasePoolPop(void){}
void objc_autoreleasePoolPush(void){}
void objc_claimAutoreleasedReturnValue(void){}
void objc_msgSend(void){}
void objc_msgSendSuper2(void){}
void objc_release(void){}
void objc_retain(void){}
void objc_retainAutoreleasedReturnValue(void){}
void objc_storeStrong(void){}
void *_objc_empty_cache = 0;
void *OBJC_CLASS_$_NSObject __asm__("_OBJC_CLASS_$_NSObject") = 0;
void *OBJC_METACLASS_$_NSObject __asm__("_OBJC_METACLASS_$_NSObject") = 0;
EOF
"$CLANG" -target arm64e-apple-ios17.0 -c "$BUILD_TMP/stubs/objc.c" -o "$BUILD_TMP/stubs/objc.o"
"$CLT/ld" -dylib -arch arm64e -platform_version ios 17.0 17.0 -syslibroot "$BUILD_TMP/stubs" \
    -install_name /usr/lib/libobjc.A.dylib \
    "$BUILD_TMP/stubs/objc.o" "$BUILD_TMP/stubs/usr/lib/libSystem.B.dylib" -o "$BUILD_TMP/stubs/libobjc.A.dylib"

cat > "$BUILD_TMP/stubs/cf.c" <<'EOF'
void __CFConstantStringClassReference(void){}
EOF
"$CLANG" -target arm64e-apple-ios17.0 -c "$BUILD_TMP/stubs/cf.c" -o "$BUILD_TMP/stubs/cf.o"
"$CLT/ld" -dylib -arch arm64e -platform_version ios 17.0 17.0 -syslibroot "$BUILD_TMP/stubs" \
    -install_name /System/Library/Frameworks/CoreFoundation.framework/CoreFoundation \
    "$BUILD_TMP/stubs/cf.o" "$BUILD_TMP/stubs/usr/lib/libSystem.B.dylib" -o "$BUILD_TMP/stubs/CoreFoundation"

cat > "$BUILD_TMP/stubs/fnd.c" <<'EOF'
void NSStringFromClass(void){}
EOF
"$CLANG" -target arm64e-apple-ios17.0 -c "$BUILD_TMP/stubs/fnd.c" -o "$BUILD_TMP/stubs/fnd.o"
"$CLT/ld" -dylib -arch arm64e -platform_version ios 17.0 17.0 -syslibroot "$BUILD_TMP/stubs" \
    -install_name /System/Library/Frameworks/Foundation.framework/Foundation \
    "$BUILD_TMP/stubs/fnd.o" "$BUILD_TMP/stubs/usr/lib/libSystem.B.dylib" -o "$BUILD_TMP/stubs/Foundation"

cat > "$BUILD_TMP/stubs/uikit.m" <<'EOF'
int UIApplicationMain(int a, char **b, void *c, void *d) { (void)a;(void)b;(void)c;(void)d; return 0; }
@interface UIResponder @end
@implementation UIResponder @end
@interface UIViewController : UIResponder @end
@implementation UIViewController @end
@interface UIAlertController : UIViewController @end
@implementation UIAlertController @end
@interface UIAlertAction @end
@implementation UIAlertAction @end
@interface UIColor @end
@implementation UIColor @end
@interface UIScreen @end
@implementation UIScreen @end
@interface UIWindow : UIResponder @end
@implementation UIWindow @end
EOF
"$CLANG" -target arm64e-apple-ios17.0 -c "$BUILD_TMP/stubs/uikit.m" -o "$BUILD_TMP/stubs/uikit.o"
"$CLT/ld" -dylib -arch arm64e -platform_version ios 17.0 17.0 -syslibroot "$BUILD_TMP/stubs" \
    -install_name /System/Library/Frameworks/UIKit.framework/UIKit \
    "$BUILD_TMP/stubs/uikit.o" "$BUILD_TMP/stubs/libobjc.A.dylib" "$BUILD_TMP/stubs/usr/lib/libSystem.B.dylib" \
    -o "$BUILD_TMP/stubs/UIKit"

"$CLT/ld" -execute -arch arm64e -platform_version ios 17.0 17.0 -syslibroot "$BUILD_TMP/stubs" \
    "$BUILD_TMP/nx_reboot_android.o" "$BUILD_TMP/stubs/usr/lib/libSystem.B.dylib" \
    -o "$BUILD_TMP/nx-reboot-android"

"$CLT/ld" -execute -arch arm64e -platform_version ios 17.0 17.0 -syslibroot "$BUILD_TMP/stubs" \
    "$BUILD_TMP/SwitchToAndroid.o" \
    "$BUILD_TMP/stubs/usr/lib/libSystem.B.dylib" \
    "$BUILD_TMP/stubs/libobjc.A.dylib" \
    "$BUILD_TMP/stubs/CoreFoundation" \
    "$BUILD_TMP/stubs/Foundation" \
    "$BUILD_TMP/stubs/UIKit" \
    -o "$BUILD_TMP/SwitchToAndroid"

"$CLT/strip" -x "$BUILD_TMP/nx-reboot-android" "$BUILD_TMP/SwitchToAndroid"
"$LDID" -Cadhoc -Hsha256 "-S$SCRIPT_DIR/entitlements.plist" -Icom.nx789j.rebootandroid "$BUILD_TMP/nx-reboot-android"
"$LDID" -Cadhoc -Hsha256 "-S$SCRIPT_DIR/entitlements.plist" -Icom.nx789j.switchandroid "$BUILD_TMP/SwitchToAndroid"

cp "$BUILD_TMP/nx-reboot-android" "$OUT_DIR/nx-reboot-android"
cp "$BUILD_TMP/SwitchToAndroid"   "$OUT_DIR/SwitchToAndroid.app/SwitchToAndroid"
cp "$SCRIPT_DIR/Info.plist" "$SCRIPT_DIR/AppIcon60x60@2x.png" "$SCRIPT_DIR/AppIcon60x60@3x.png" "$OUT_DIR/SwitchToAndroid.app/"
echo "Built $OUT_DIR/SwitchToAndroid.app and $OUT_DIR/nx-reboot-android"
