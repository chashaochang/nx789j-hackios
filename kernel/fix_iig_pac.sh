#!/usr/bin/env bash
# Fix Linux `iig` SimpleMemberFunctionCast PAC discriminator mismatch (0xa2a5 vs 0xbcad)
# after a clean XNU BUILD/obj rebuild, recompile *.iig.o, relink mach.development.bcm2837,
# and audit IOService::_Dispatch disassembly.
set -euo pipefail

UNIXNU_LINUX_ROOT="${UNIXNU_LINUX_ROOT:-/opt/unixnu-linux}"
XNU="${NX789J_XNU:-${XNU:-}}"
SDK="${NX789J_SDK:-${SDK:-$UNIXNU_LINUX_ROOT/sdk/iPhoneOS.xnu.sdk}}"
PLATFORM_PATH="${UNIXNU_PLATFORM_PATH:-$(dirname "$SDK")/Platforms/iPhoneOS.platform}"
OBJ="${OBJ:-${XNU:+$XNU/BUILD/obj/DEVELOPMENT_ARM64_BCM2837}}"
ATH12K_OBJ="${ATH12K_OBJ:-}"
USBCDC_LIB="${USBCDC_LIB:-}"
OUT="${NX789J_OUT:-${OUT:-./out}}"
LOG_FILE="${LOG_FILE:-$OUT/xnu-iig-pac-fix.log}"

if [ -z "$XNU" ] || [ ! -d "$XNU" ]; then
  echo "ERROR: Set NX789J_XNU (or XNU) to your XNU 12377 source tree." >&2
  exit 1
fi
if [ ! -d "$OBJ/iokit" ]; then
  echo "ERROR: Missing iokit build dir: $OBJ/iokit (run initial XNU build first)." >&2
  exit 1
fi
if [ ! -d "$SDK" ]; then
  echo "ERROR: Missing iPhoneOS SDK: $SDK (set NX789J_SDK)." >&2
  exit 1
fi
if [ -z "$ATH12K_OBJ" ] || [ ! -f "$ATH12K_OBJ" ]; then
  echo "ERROR: Set ATH12K_OBJ to your built ath12k.o." >&2
  exit 1
fi
if [ -z "$USBCDC_LIB" ] || [ ! -f "$USBCDC_LIB" ]; then
  echo "ERROR: Set USBCDC_LIB to your built libNx789jUsbCdc.a." >&2
  exit 1
fi

mkdir -p "$OUT"

echo "=== [1/3] Applying cfnty-typed SimpleMemberFunctionCast patch to all .iig.cpp ==="
python3 - "$OBJ/iokit" <<'PY'
import re, sys
from pathlib import Path
root = Path(sys.argv[1])

good = """#if __has_builtin(__builtin_load_member_function_pointer)
#define SimpleMemberFunctionCast(cfnty, self, func) (cfnty)__builtin_load_member_function_pointer(self, func)
#elif __has_feature(ptrauth_member_function_pointer_type_discrimination)
#include <ptrauth.h>
#define SimpleMemberFunctionCast(cfnty, self, func) ({ union { __typeof__(func) memfun; cfnty cfun; } pair; pair.memfun = func; pair.cfun ? ptrauth_auth_and_resign(pair.cfun, ptrauth_key_function_pointer, ptrauth_type_discriminator(__typeof__(func)), ptrauth_key_function_pointer, ptrauth_function_pointer_type_discriminator(cfnty)) : (cfnty)0; })
#else
#define SimpleMemberFunctionCast(cfnty, self, func) ({ union { typeof(func) memfun; cfnty cfun; } pair; pair.memfun = func; pair.cfun; })
#endif"""

pat = re.compile(
    r"#if __has_builtin\(__builtin_load_member_function_pointer\).*?#endif",
    re.DOTALL,
)

patched = 0
for p in sorted(root.rglob("*.iig.cpp")):
    txt = p.read_text(encoding="utf-8")
    if pat.search(txt):
        new_txt, n = pat.subn(good, txt, count=1)
        assert n == 1
        p.write_text(new_txt, encoding="utf-8")
        patched += 1
print(f"Patched {patched} .iig.cpp files with cfnty-typed ptrauth_auth_and_resign")
assert patched >= 18, f"Expected >= 18 .iig.cpp files, got {patched}"
PY

echo "=== [2/3] Recompiling ONLY .iig.o objects & relinking mach.development.bcm2837 ==="
find "$OBJ/iokit" -name "*.iig.o" -delete
rm -f "$OBJ/mach.development.bcm2837" "$OBJ/mach.development.bcm2837.unstripped" "$OBJ/mach.development.bcm2837.unstripped.noctf"

export DARWIN_TRIPLE="arm64e-apple-ios26.0"
export CROSS_EXTRA_FLAGS="-fptrauth-function-pointer-type-discrimination -mllvm -disable-atexit-based-global-dtor-lowering"
export PATH="$UNIXNU_LINUX_ROOT/CommandLineTools/usr/bin:$UNIXNU_LINUX_ROOT/XcodeDefault.xctoolchain/usr/bin:$UNIXNU_LINUX_ROOT/bin:/usr/local/bin:/usr/bin:/bin"
export XNU_TOOLCHAIN_BIN="$UNIXNU_LINUX_ROOT/CommandLineTools/usr/bin $UNIXNU_LINUX_ROOT/XcodeDefault.xctoolchain/usr/bin"
export UNIXNU_SDKROOT="$SDK"
export UNIXNU_SDK_VERSION="26.0"
export UNIXNU_PLATFORM_PATH="$PLATFORM_PATH"
export PLATFORM=iPhoneOS
export HOST_CC="$UNIXNU_LINUX_ROOT/CommandLineTools/usr/bin/xnu-host-cc"
export MIGCOM="$UNIXNU_LINUX_ROOT/CommandLineTools/usr/libexec/migcom"
export XNU_SDK_PATH="$SDK"
export LC_ALL=C

MEM_BYTES="$(awk '/MemTotal/{printf "%d", $2*1024}' /proc/meminfo)"
NCPU="$(nproc)"
make -C "$XNU" -j"$NCPU" \
  REDWOOD_OBJECTS="$ATH12K_OBJ -Wl,-force_load,$USBCDC_LIB" \
  SDKROOT="$SDK" SDKROOT_RESOLVED="$SDK" \
  ARCH_CONFIGS=ARM64 MACHINE_CONFIGS=BCM2837 KERNEL_CONFIGS=DEVELOPMENT \
  ARCH_STRING_FOR_CURRENT_MACHINE_CONFIG=arm64e \
  RC_DARWIN_KERNEL_VERSION=12377.121.6 \
  TIGHTBEAMC=tightbeamc-not-supported \
  BUILD_WERROR=0 BUILD_LTO=0 DO_CTFMERGE=0 BUILD_DSYM=0 \
  HOST_CC="$HOST_CC" PLUTIL="/usr/bin/plutil" HOST_OS_VERSION=15.0 \
  MEMORY_SIZE="$MEM_BYTES" SYSCTL_HW_PHYSICALCPU="$NCPU" SYSCTL_HW_LOGICALCPU="$NCPU" \
  LD_KERNEL_LIBS="$SDK/usr/local/lib/kernel/libcc_kext.a" \
  LOGCOLORS=n \
  > "$LOG_FILE" 2>&1 || { tail -n 50 "$LOG_FILE" >&2; exit 1; }

cp -f "$OBJ/mach.development.bcm2837" "$OUT/mach.development.bcm2837"

echo "=== [3/3] Strict Disassembly Audit of IOService::_Dispatch PAC ==="
python3 - "$OUT/mach.development.bcm2837" <<'PY'
import subprocess, sys
k = sys.argv[1]
dis = subprocess.check_output(["llvm-objdump", "-d", "--disassemble-symbols=__ZN9IOService9_DispatchEPS_5IORPC", k], text=True)
assert "0xa2a5" not in dis, "FATAL: mismatched 0xa2a5 PAC discriminator still present!"
assert "blraaz" not in dis, "FATAL: mismatched blraaz present!"
for ln in dis.splitlines():
    if "0xbcad" in ln or "blraa" in ln:
        print(" ", ln)
print("PAC_AUDIT_100PCT_CLEAN_OK")
PY
echo "Output kernel: $OUT/mach.development.bcm2837"
